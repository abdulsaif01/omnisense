package com.omnisense.omnisense

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.speech.RecognitionListener
import android.speech.RecognitionService
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import android.util.Log
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.Locale

class MainActivity : FlutterActivity() {
    companion object {
        private const val VOICE_CHANNEL = "com.omnisense/voice"
        private const val UPDATER_CHANNEL = "com.omnisense.omnisense/updater"
        private const val VOICE_INTENT_REQUEST_CODE = 49012
        private const val TAG = "OmniSenseVoice"
    }

    private var voiceChannel: MethodChannel? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    private var speechRecognizer: SpeechRecognizer? = null
    private var activeSessionId: Long = 0L
    private var isListeningActive: Boolean = false
    private var isReadyForSpeech: Boolean = false
    private var hasSpeechStarted: Boolean = false
    private var sessionTerminalSent: Boolean = false
    private var fallbackActivityLaunched: Boolean = false
    private var lastPartialText: String = ""
    private var minRmsSeen: Float = 1000f
    private var maxRmsSeen: Float = -1000f
    private var lastRmsEmitTimeMs: Long = 0L

    private var readyWatchdogRunnable: Runnable? = null
    private var stopTimeoutRunnable: Runnable? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        voiceChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, VOICE_CHANNEL).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "initialize" -> handleInitialize(result)
                    "diagnostics" -> handleDiagnostics(result)
                    "startListening" -> {
                        val preferOnDevice = call.argument<Boolean>("onDevice") ?: false
                        val preferSystemUiFallback = call.argument<Boolean>("allowActivityFallback") ?: true
                        handleStartListening(preferOnDevice, preferSystemUiFallback, result)
                    }
                    "stopListening" -> handleStopListening(result)
                    "cancelListening" -> handleCancelListening(result)
                    else -> result.notImplemented()
                }
            }
        }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UPDATER_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "getAppVersion" -> handleGetAppVersion(result)
                "installApk" -> {
                    val path = call.argument<String>("path") ?: ""
                    handleInstallApk(path, result)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun handleGetAppVersion(result: MethodChannel.Result) {
        try {
            val pkgInfo = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                packageManager.getPackageInfo(packageName, PackageManager.PackageInfoFlags.of(0))
            } else {
                @Suppress("DEPRECATION")
                packageManager.getPackageInfo(packageName, 0)
            }
            val versionCode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
                pkgInfo.longVersionCode
            } else {
                @Suppress("DEPRECATION")
                pkgInfo.versionCode.toLong()
            }
            result.success(mapOf("versionName" to (pkgInfo.versionName ?: "3.0.0"), "versionCode" to versionCode))
        } catch (e: Exception) {
            result.error("VERSION_ERROR", e.message, null)
        }
    }

    private fun handleInstallApk(apkPath: String, result: MethodChannel.Result) {
        try {
            val file = File(apkPath)
            if (!file.exists()) {
                result.error("FILE_NOT_FOUND", "APK file not found at $apkPath", null)
                return
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && !packageManager.canRequestPackageInstalls()) {
                val settingsIntent = Intent(
                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:$packageName")
                ).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                startActivity(settingsIntent)
                result.success("permission_required")
                return
            }
            val apkUri = FileProvider.getUriForFile(this, "${packageName}.fileprovider", file)
            val installIntent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(apkUri, "application/vnd.android.package-archive")
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            startActivity(installIntent)
            result.success("started")
        } catch (e: Exception) {
            result.error("INSTALL_ERROR", e.message, null)
        }
    }

    private fun buildDiagnosticsMap(): Map<String, Any> {
        val hasPerm = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.RECORD_AUDIO
        ) == PackageManager.PERMISSION_GRANTED

        val audioManager = getSystemService(Context.AUDIO_SERVICE) as? AudioManager
        val isMicMuted = audioManager?.isMicrophoneMute ?: false

        val inlineAvailable = SpeechRecognizer.isRecognitionAvailable(this)
        val onDeviceAvailable = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            SpeechRecognizer.isOnDeviceRecognitionAvailable(this)
        } else {
            false
        }

        val recognitionServices = try {
            packageManager.queryIntentServices(Intent(RecognitionService.SERVICE_INTERFACE), 0)
        } catch (e: Exception) {
            emptyList()
        }

        val intentActivityAvailable = try {
            val probe = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH)
            probe.resolveActivity(packageManager) != null
        } catch (e: Exception) {
            false
        }

        val available = hasPerm && (inlineAvailable || onDeviceAvailable || intentActivityAvailable)
        val serviceNames = recognitionServices.mapNotNull { it.serviceInfo?.packageName }.distinct()

        return mapOf(
            "available" to available,
            "hasPermission" to hasPerm,
            "isMicMuted" to isMicMuted,
            "inlineAvailable" to inlineAvailable,
            "onDeviceAvailable" to onDeviceAvailable,
            "intentActivityAvailable" to intentActivityAvailable,
            "recognizerCount" to recognitionServices.size,
            "recognitionPackages" to serviceNames
        )
    }

    private fun handleInitialize(result: MethodChannel.Result) {
        mainHandler.post {
            val diag = buildDiagnosticsMap()
            Log.d(
                TAG,
                "[VOICE] initialize: available=${diag["available"]}, perm=${diag["hasPermission"]}, " +
                    "inline=${diag["inlineAvailable"]}, onDevice=${diag["onDeviceAvailable"]}, " +
                    "intentUi=${diag["intentActivityAvailable"]}, micMuted=${diag["isMicMuted"]}, " +
                    "services=${diag["recognitionPackages"]}"
            )
            result.success(diag)
        }
    }

    private fun handleDiagnostics(result: MethodChannel.Result) {
        mainHandler.post {
            result.success(buildDiagnosticsMap())
        }
    }

    private fun resolveLanguageTag(): String {
        val sysLocale = Locale.getDefault()
        return if (sysLocale.language.equals("en", ignoreCase = true)) {
            sysLocale.toLanguageTag()
        } else {
            "en-US"
        }
    }

    private fun buildRecognizerIntent(onDevice: Boolean): Intent {
        return Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
            putExtra(RecognizerIntent.EXTRA_CALLING_PACKAGE, packageName)
            putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 5)
            putExtra(RecognizerIntent.EXTRA_LANGUAGE, resolveLanguageTag())
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_MINIMUM_LENGTH_MILLIS, 2500L)
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_COMPLETE_SILENCE_LENGTH_MILLIS, 2500L)
            putExtra(RecognizerIntent.EXTRA_SPEECH_INPUT_POSSIBLY_COMPLETE_SILENCE_LENGTH_MILLIS, 2000L)
            if (onDevice) {
                putExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, true)
            }
        }
    }

    private fun handleStartListening(
        preferOnDevice: Boolean,
        allowActivityFallback: Boolean,
        result: MethodChannel.Result
    ) {
        mainHandler.post {
            val hasPerm = ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.RECORD_AUDIO
            ) == PackageManager.PERMISSION_GRANTED

            if (!hasPerm) {
                Log.e(TAG, "[VOICE ERROR] RECORD_AUDIO permission missing at startListening.")
                emitError("error_permission")
                result.success(false)
                return@post
            }

            val audioManager = getSystemService(Context.AUDIO_SERVICE) as? AudioManager
            if (audioManager?.isMicrophoneMute == true) {
                Log.w(TAG, "[VOICE WARN] System microphone is muted.")
                emitError("error_mic_muted")
                result.success(false)
                return@post
            }

            destroyCurrentRecognizerLocked()
            cancelWatchdogsLocked()

            activeSessionId += 1L
            val sessionId = activeSessionId
            isListeningActive = true
            isReadyForSpeech = false
            hasSpeechStarted = false
            sessionTerminalSent = false
            fallbackActivityLaunched = false
            lastPartialText = ""
            minRmsSeen = 1000f
            maxRmsSeen = -1000f

            val inlineAvailable = SpeechRecognizer.isRecognitionAvailable(this)
            val onDeviceAvailable = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                SpeechRecognizer.isOnDeviceRecognitionAvailable(this)
            } else {
                false
            }

            if (!inlineAvailable && !onDeviceAvailable) {
                if (allowActivityFallback && launchSystemSpeechActivityFallback(sessionId)) {
                    result.success(true)
                    return@post
                }
                Log.e(TAG, "[VOICE ERROR] Neither SpeechRecognizer service nor Voice Activity available.")
                emitErrorForSession(sessionId, "error_recognizer_unavailable")
                result.success(false)
                return@post
            }

            val useOnDevice = (preferOnDevice && onDeviceAvailable) || (!inlineAvailable && onDeviceAvailable)
            val recognizer = try {
                if (useOnDevice && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                    Log.d(TAG, "[VOICE] Creating on-device SpeechRecognizer (session=$sessionId)")
                    SpeechRecognizer.createOnDeviceSpeechRecognizer(applicationContext)
                } else {
                    Log.d(TAG, "[VOICE] Creating default system SpeechRecognizer (session=$sessionId)")
                    SpeechRecognizer.createSpeechRecognizer(applicationContext)
                }
            } catch (e: Exception) {
                Log.e(TAG, "[VOICE ERROR] Failed to create SpeechRecognizer: ${e.message}")
                null
            }

            if (recognizer == null) {
                if (allowActivityFallback && launchSystemSpeechActivityFallback(sessionId)) {
                    result.success(true)
                    return@post
                }
                emitErrorForSession(sessionId, "error_recognizer_unavailable")
                result.success(false)
                return@post
            }

            speechRecognizer = recognizer
            recognizer.setRecognitionListener(object : RecognitionListener {
                override fun onReadyForSpeech(params: Bundle?) {
                    if (sessionId != activeSessionId || sessionTerminalSent) return
                    isReadyForSpeech = true
                    cancelReadyWatchdogLocked()
                    Log.d(TAG, "[VOICE] Microphone ready for speech (session=$sessionId)")
                    emitStatus("ready")
                }

                override fun onBeginningOfSpeech() {
                    if (sessionId != activeSessionId || sessionTerminalSent) return
                    hasSpeechStarted = true
                    Log.d(TAG, "[VOICE] Audio speech input started (session=$sessionId)")
                    emitStatus("speech_started")
                }

                override fun onRmsChanged(rmsdB: Float) {
                    if (sessionId != activeSessionId || sessionTerminalSent) return
                    if (rmsdB < minRmsSeen) minRmsSeen = rmsdB
                    if (rmsdB > maxRmsSeen) maxRmsSeen = rmsdB
                    val now = System.currentTimeMillis()
                    if (now - lastRmsEmitTimeMs >= 140L) {
                        lastRmsEmitTimeMs = now
                        voiceChannel?.invokeMethod("onSoundLevel", rmsdB.toDouble())
                    }
                }

                override fun onBufferReceived(buffer: ByteArray?) {}

                override fun onEndOfSpeech() {
                    if (sessionId != activeSessionId || sessionTerminalSent) return
                    Log.d(TAG, "[VOICE] End of speech detected (maxRms=$maxRmsSeen, partialLen=${lastPartialText.length})")
                    emitStatus("processing_speech")
                }

                override fun onError(error: Int) {
                    if (sessionId != activeSessionId || sessionTerminalSent) return
                    cancelWatchdogsLocked()
                    val code = mapSpeechError(error)
                    Log.w(
                        TAG,
                        "[VOICE] onError code=$error ($code) ready=$isReadyForSpeech speech=$hasSpeechStarted " +
                            "maxRms=$maxRmsSeen partialLen=${lastPartialText.length}"
                    )

                    // Recover valid partial speech if recognizer emitted timeout/no-match after capturing words.
                    if ((error == SpeechRecognizer.ERROR_NO_MATCH || error == SpeechRecognizer.ERROR_SPEECH_TIMEOUT) &&
                        lastPartialText.isNotBlank()
                    ) {
                        val recovered = lastPartialText.trim()
                        Log.d(TAG, "[VOICE] Recovering partial transcript after $code: \"$recovered\"")
                        emitFinalTranscriptForSession(sessionId, recovered)
                        destroyCurrentRecognizerLocked()
                        return
                    }

                    // If headless service failed to bind (never reached onReadyForSpeech), try system voice dialog fallback once.
                    val serviceFailedToBind = !isReadyForSpeech && (
                        error == SpeechRecognizer.ERROR_CLIENT ||
                            error == SpeechRecognizer.ERROR_SERVER_DISCONNECTED ||
                            error == SpeechRecognizer.ERROR_LANGUAGE_UNAVAILABLE ||
                            (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && error == 12) // ERROR_LANGUAGE_NOT_SUPPORTED
                        )
                    if (allowActivityFallback && serviceFailedToBind && !fallbackActivityLaunched) {
                        destroyCurrentRecognizerLocked()
                        if (launchSystemSpeechActivityFallback(sessionId)) {
                            return
                        }
                    }

                    destroyCurrentRecognizerLocked()
                    emitErrorForSession(sessionId, code)
                }

                override fun onResults(results: Bundle?) {
                    if (sessionId != activeSessionId || sessionTerminalSent) return
                    cancelWatchdogsLocked()
                    val list = results?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                    val best = list?.firstOrNull { !it.isNullOrBlank() }?.trim() ?: lastPartialText.trim()
                    Log.d(TAG, "[VOICE] onResults (maxRms=$maxRmsSeen): \"$best\"")
                    destroyCurrentRecognizerLocked()
                    if (best.isNotEmpty()) {
                        emitFinalTranscriptForSession(sessionId, best)
                    } else {
                        emitErrorForSession(sessionId, "error_no_match")
                    }
                }

                override fun onPartialResults(partialResults: Bundle?) {
                    if (sessionId != activeSessionId || sessionTerminalSent) return
                    val list = partialResults?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                    val partial = list?.firstOrNull { !it.isNullOrBlank() }?.trim() ?: ""
                    if (partial.isNotEmpty()) {
                        lastPartialText = partial
                        Log.d(TAG, "[VOICE] Partial transcript: \"$partial\"")
                        voiceChannel?.invokeMethod("onPartialResult", partial)
                    }
                }

                override fun onEvent(eventType: Int, params: Bundle?) {}
            })

            val intent = buildRecognizerIntent(useOnDevice)
            try {
                recognizer.startListening(intent)
                emitStatus("listening")

                // Watchdog: if headless RecognitionService never calls onReadyForSpeech within 4.5s, fall back cleanly.
                val watchdog = Runnable {
                    if (sessionId != activeSessionId || sessionTerminalSent || isReadyForSpeech) return@Runnable
                    Log.w(TAG, "[VOICE WARN] Recognizer did not reach onReadyForSpeech within 4.5s.")
                    destroyCurrentRecognizerLocked()
                    if (allowActivityFallback && launchSystemSpeechActivityFallback(sessionId)) {
                        return@Runnable
                    }
                    emitErrorForSession(sessionId, "error_recognizer_unavailable")
                }
                readyWatchdogRunnable = watchdog
                mainHandler.postDelayed(watchdog, 4500L)
                result.success(true)
            } catch (e: Exception) {
                Log.e(TAG, "[VOICE ERROR] startListening threw exception: ${e.message}")
                destroyCurrentRecognizerLocked()
                if (allowActivityFallback && launchSystemSpeechActivityFallback(sessionId)) {
                    result.success(true)
                } else {
                    emitErrorForSession(sessionId, "error_recognizer_unavailable")
                    result.success(false)
                }
            }
        }
    }

    private fun launchSystemSpeechActivityFallback(sessionId: Long): Boolean {
        return try {
            val intent = buildRecognizerIntent(false).apply {
                putExtra(RecognizerIntent.EXTRA_PROMPT, "OmniSense is listening. Speak your command.")
            }
            if (intent.resolveActivity(packageManager) == null) {
                Log.w(TAG, "[VOICE] No RecognizerIntent Activity available for fallback.")
                false
            } else {
                fallbackActivityLaunched = true
                Log.d(TAG, "[VOICE] Launching system RecognizerIntent UI fallback (session=$sessionId)")
                emitStatus("listening")
                @Suppress("DEPRECATION")
                startActivityForResult(intent, VOICE_INTENT_REQUEST_CODE)
                true
            }
        } catch (e: Exception) {
            Log.e(TAG, "[VOICE ERROR] Failed to launch RecognizerIntent fallback: ${e.message}")
            false
        }
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != VOICE_INTENT_REQUEST_CODE) return
        val sessionId = activeSessionId
        if (sessionTerminalSent || !fallbackActivityLaunched) return

        mainHandler.post {
            if (resultCode == Activity.RESULT_OK && data != null) {
                val results = data.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS)
                val transcript = results?.firstOrNull { !it.isNullOrBlank() }?.trim() ?: ""
                Log.d(TAG, "[VOICE] RecognizerIntent fallback result: \"$transcript\"")
                if (transcript.isNotEmpty()) {
                    emitFinalTranscriptForSession(sessionId, transcript)
                } else {
                    emitErrorForSession(sessionId, "error_no_match")
                }
            } else {
                Log.w(TAG, "[VOICE] RecognizerIntent fallback cancelled or failed (resultCode=$resultCode)")
                emitErrorForSession(sessionId, "error_no_match")
            }
        }
    }

    private fun handleStopListening(result: MethodChannel.Result) {
        mainHandler.post {
            val sessionId = activeSessionId
            Log.d(TAG, "[VOICE] stopListening requested (session=$sessionId, isListening=$isListeningActive)")
            if (!isListeningActive || sessionTerminalSent) {
                result.success(true)
                return@post
            }
            try {
                speechRecognizer?.stopListening()
            } catch (e: Exception) {
                Log.w(TAG, "[VOICE WARN] speechRecognizer.stopListening failed: ${e.message}")
            }

            // Guarantee final delivery or clean timeout within 2.5s after manual stop.
            val timeout = Runnable {
                if (sessionId != activeSessionId || sessionTerminalSent) return@Runnable
                val partial = lastPartialText.trim()
                destroyCurrentRecognizerLocked()
                if (partial.isNotEmpty()) {
                    Log.d(TAG, "[VOICE] Delivering captured partial after stop timeout: \"$partial\"")
                    emitFinalTranscriptForSession(sessionId, partial)
                } else {
                    emitErrorForSession(sessionId, "error_speech_timeout")
                }
            }
            stopTimeoutRunnable = timeout
            mainHandler.postDelayed(timeout, 2500L)
            result.success(true)
        }
    }

    private fun handleCancelListening(result: MethodChannel.Result) {
        mainHandler.post {
            Log.d(TAG, "[VOICE] cancelListening requested (session=$activeSessionId)")
            cancelWatchdogsLocked()
            sessionTerminalSent = true
            isListeningActive = false
            activeSessionId += 1L
            lastPartialText = ""
            try {
                speechRecognizer?.cancel()
            } catch (_: Exception) {}
            destroyCurrentRecognizerLocked()
            emitStatus("cancelled")
            result.success(true)
        }
    }

    private fun emitStatus(status: String) {
        voiceChannel?.invokeMethod("onStatus", status)
    }

    private fun emitError(errorCode: String) {
        voiceChannel?.invokeMethod("onError", errorCode)
    }

    private fun emitErrorForSession(sessionId: Long, errorCode: String) {
        if (sessionId != activeSessionId || sessionTerminalSent) return
        sessionTerminalSent = true
        isListeningActive = false
        emitError(errorCode)
        emitStatus("done")
    }

    private fun emitFinalTranscriptForSession(sessionId: Long, transcript: String) {
        if (sessionId != activeSessionId || sessionTerminalSent) return
        sessionTerminalSent = true
        isListeningActive = false
        voiceChannel?.invokeMethod("onFinalResult", transcript)
        emitStatus("done")
    }

    private fun mapSpeechError(error: Int): String {
        return when (error) {
            SpeechRecognizer.ERROR_AUDIO -> "error_audio_error"
            SpeechRecognizer.ERROR_CLIENT -> "error_client"
            SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> "error_permission"
            SpeechRecognizer.ERROR_NETWORK -> "error_network"
            SpeechRecognizer.ERROR_NETWORK_TIMEOUT -> "error_network_timeout"
            SpeechRecognizer.ERROR_NO_MATCH -> "error_no_match"
            SpeechRecognizer.ERROR_RECOGNIZER_BUSY -> "error_busy"
            SpeechRecognizer.ERROR_SERVER -> "error_server"
            SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> "error_speech_timeout"
            SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED -> "error_language_not_supported"
            SpeechRecognizer.ERROR_LANGUAGE_UNAVAILABLE -> "error_language_unavailable"
            SpeechRecognizer.ERROR_SERVER_DISCONNECTED -> "error_server_disconnected"
            SpeechRecognizer.ERROR_TOO_MANY_REQUESTS -> "error_too_many_requests"
            else -> "error_unknown_$error"
        }
    }

    private fun cancelReadyWatchdogLocked() {
        readyWatchdogRunnable?.let { mainHandler.removeCallbacks(it) }
        readyWatchdogRunnable = null
    }

    private fun cancelWatchdogsLocked() {
        cancelReadyWatchdogLocked()
        stopTimeoutRunnable?.let { mainHandler.removeCallbacks(it) }
        stopTimeoutRunnable = null
    }

    private fun destroyCurrentRecognizerLocked() {
        isListeningActive = false
        try {
            speechRecognizer?.destroy()
        } catch (e: Exception) {
            Log.w(TAG, "[VOICE WARN] Error destroying SpeechRecognizer: ${e.message}")
        } finally {
            speechRecognizer = null
        }
    }

    override fun onDestroy() {
        cancelWatchdogsLocked()
        destroyCurrentRecognizerLocked()
        super.onDestroy()
    }
}
