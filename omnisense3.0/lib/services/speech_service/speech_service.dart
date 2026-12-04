import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:speech_to_text/speech_to_text.dart' as stt;

abstract class SpeechRecognitionService {
  Future<bool> initialize({Function(String status)? onStatus});
  Future<void> startListening({
    required Function(String text) onResult,
    required Function(String status) onStatusChanged,
    required Function(String error) onError,
    Function(String finalText)? onFinalResult,
    Function(double rms)? onSoundLevel,
  });
  Future<void> stopListening();
  Future<void> cancelListening();
  bool get isListening;
  bool get isAvailable;
  String get lastDiagnostic;
}

class AndroidSpeechRecognitionService implements SpeechRecognitionService {
  static const MethodChannel _voiceChannel = MethodChannel('com.omnisense/voice');

  final stt.SpeechToText _fallbackSpeech = stt.SpeechToText();
  bool _handlerRegistered = false;
  bool _useNativeAndroidBridge = false;
  bool _isAvailable = false;
  bool _isListeningState = false;
  int _activeSessionId = 0;
  bool _sessionTerminalEmitted = false;
  String _lastTranscript = '';
  String _lastDiagnostic = 'Not initialized';
  Completer<void>? _finalResultCompleter;

  Function(String text)? _activeResultCallback;
  Function(String finalText)? _activeFinalCallback;
  Function(String status)? _activeStatusCallback;
  Function(String error)? _activeErrorCallback;
  Function(double rms)? _activeSoundLevelCallback;

  @override
  bool get isListening =>
      _useNativeAndroidBridge ? _isListeningState : _fallbackSpeech.isListening;

  @override
  bool get isAvailable => _isAvailable;

  @override
  String get lastDiagnostic => _lastDiagnostic;

  String get lastTranscript => _lastTranscript;

  bool get _shouldUseNativeChannel =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  void _ensureNativeHandler() {
    if (_handlerRegistered) return;
    _handlerRegistered = true;
    _voiceChannel.setMethodCallHandler(_handleNativeVoiceCallback);
  }

  Future<dynamic> _handleNativeVoiceCallback(MethodCall call) async {
    final sessionId = _activeSessionId;
    switch (call.method) {
      case 'onPartialResult':
        final text = (call.arguments as String? ?? '').trim();
        debugPrint('[VOICE] Partial transcript (session=$sessionId): "$text"');
        if (text.isNotEmpty) {
          _lastTranscript = text;
          _activeResultCallback?.call(text);
        }
        break;
      case 'onFinalResult':
        final text = (call.arguments as String? ?? '').trim();
        debugPrint('[VOICE] Final transcript (session=$sessionId): "$text"');
        _isListeningState = false;
        if (text.isNotEmpty) {
          _lastTranscript = text;
          _activeResultCallback?.call(text);
          _activeFinalCallback?.call(text);
        }
        if (_finalResultCompleter != null && !_finalResultCompleter!.isCompleted) {
          _finalResultCompleter!.complete();
        }
        break;
      case 'onStatus':
        final status = call.arguments as String? ?? '';
        debugPrint('[VOICE] Native status (session=$sessionId): $status');
        if (status == 'listening' ||
            status == 'ready' ||
            status == 'speech_started' ||
            status == 'processing_speech') {
          _isListeningState = status != 'processing_speech';
          _activeStatusCallback?.call(status);
        } else if (status == 'done' || status == 'cancelled') {
          _isListeningState = false;
          if (_finalResultCompleter != null && !_finalResultCompleter!.isCompleted) {
            _finalResultCompleter!.complete();
          }
          if (!_sessionTerminalEmitted) {
            _sessionTerminalEmitted = true;
            _activeStatusCallback?.call(status == 'cancelled' ? 'cancelled' : 'done');
          }
        }
        break;
      case 'onError':
        final errorCode = call.arguments as String? ?? 'error_unknown';
        debugPrint('[VOICE ERROR] Native error (session=$sessionId): $errorCode');
        _isListeningState = false;
        if (_finalResultCompleter != null && !_finalResultCompleter!.isCompleted) {
          _finalResultCompleter!.complete();
        }
        if (!_sessionTerminalEmitted) {
          _sessionTerminalEmitted = true;
          _activeErrorCallback?.call(errorCode);
        }
        break;
      case 'onSoundLevel':
        final rms = (call.arguments as num?)?.toDouble() ?? 0.0;
        _activeSoundLevelCallback?.call(rms);
        break;
    }
    return null;
  }

  @override
  Future<bool> initialize({Function(String status)? onStatus}) async {
    _activeStatusCallback = onStatus;

    if (_shouldUseNativeChannel) {
      _ensureNativeHandler();
      try {
        debugPrint('[VOICE] Initializing native Android SpeechRecognizer bridge...');
        final rawDiag = await _voiceChannel.invokeMapMethod<String, dynamic>('initialize');
        _useNativeAndroidBridge = true;
        final available = rawDiag?['available'] == true;
        final hasPermission = rawDiag?['hasPermission'] == true;
        final isMicMuted = rawDiag?['isMicMuted'] == true;
        final inlineAvailable = rawDiag?['inlineAvailable'] == true;
        final onDeviceAvailable = rawDiag?['onDeviceAvailable'] == true;
        final intentUiAvailable = rawDiag?['intentActivityAvailable'] == true;
        final pkgs = rawDiag?['recognitionPackages'];

        _isAvailable = available;
        if (!hasPermission) {
          _lastDiagnostic = 'error_permission';
        } else if (isMicMuted) {
          _lastDiagnostic = 'error_mic_muted';
        } else if (!available) {
          _lastDiagnostic = 'error_recognizer_unavailable';
        } else {
          _lastDiagnostic =
              'Ready (inline=$inlineAvailable, onDevice=$onDeviceAvailable, intentUi=$intentUiAvailable, pkgs=$pkgs)';
        }
        debugPrint('[VOICE] Native init complete: available=$_isAvailable | $_lastDiagnostic');
        return _isAvailable;
      } on MissingPluginException {
        debugPrint('[VOICE WARN] Native bridge not attached; trying plugin fallback.');
        _useNativeAndroidBridge = false;
      } catch (e) {
        debugPrint('[VOICE ERROR] Native speech init failed: $e');
        _useNativeAndroidBridge = false;
      }
    }

    if (_isAvailable) return true;
    try {
      debugPrint('[VOICE] Initializing fallback SpeechToText plugin...');
      _isAvailable = await _fallbackSpeech.initialize(
        debugLogging: kDebugMode,
        onError: (errorNotification) {
          final errorMsg = errorNotification.errorMsg;
          debugPrint('[VOICE ERROR] Plugin error: $errorMsg');
          _isListeningState = false;
          if (_finalResultCompleter != null && !_finalResultCompleter!.isCompleted) {
            _finalResultCompleter!.complete();
          }
          if (!_sessionTerminalEmitted && _activeErrorCallback != null) {
            _sessionTerminalEmitted = true;
            _activeErrorCallback!(errorMsg);
          }
        },
        onStatus: (status) {
          debugPrint('[VOICE] Plugin status: $status');
          if (status == 'done' && !_sessionTerminalEmitted) {
            _sessionTerminalEmitted = true;
            _isListeningState = false;
            if (_finalResultCompleter != null && !_finalResultCompleter!.isCompleted) {
              _finalResultCompleter!.complete();
            }
            _activeStatusCallback?.call('done');
          } else if (status != 'done') {
            _activeStatusCallback?.call(status);
          }
        },
      );
      _lastDiagnostic = _isAvailable ? 'Fallback STT ready' : 'Fallback STT unavailable';
      debugPrint('[VOICE] Fallback recognizer available=$_isAvailable');
    } catch (e) {
      debugPrint('[VOICE ERROR] Fallback speech recognizer init exception: $e');
      _isAvailable = false;
      _lastDiagnostic = 'error_recognizer_unavailable';
    }
    return _isAvailable;
  }

  @override
  Future<void> startListening({
    required Function(String text) onResult,
    required Function(String status) onStatusChanged,
    required Function(String error) onError,
    Function(String finalText)? onFinalResult,
    Function(double rms)? onSoundLevel,
  }) async {
    _activeSessionId++;
    final int sessionId = _activeSessionId;
    _sessionTerminalEmitted = false;
    _lastTranscript = '';
    _finalResultCompleter = Completer<void>();
    _activeResultCallback = onResult;
    _activeFinalCallback = onFinalResult;
    _activeStatusCallback = onStatusChanged;
    _activeErrorCallback = onError;
    _activeSoundLevelCallback = onSoundLevel;

    // Always re-verify availability/permission cleanly before starting mic capture
    final initOk = await initialize(onStatus: onStatusChanged);
    if (sessionId != _activeSessionId) return;
    if (!initOk) {
      final errCode = _lastDiagnostic.startsWith('error_')
          ? _lastDiagnostic
          : 'error_recognizer_unavailable';
      debugPrint('[VOICE ERROR] Cannot start listening: $errCode');
      if (!_sessionTerminalEmitted) {
        _sessionTerminalEmitted = true;
        onError(errCode);
      }
      return;
    }

    if (_useNativeAndroidBridge) {
      try {
        debugPrint('[VOICE] Starting native Android microphone & SpeechRecognizer (session=$sessionId)');
        _isListeningState = true;
        onStatusChanged('listening');
        final started = await _voiceChannel.invokeMethod<bool>(
          'startListening',
          {
            'onDevice': false,
            'allowActivityFallback': true,
          },
        );
        if (started != true && !_sessionTerminalEmitted && sessionId == _activeSessionId) {
          _isListeningState = false;
          _sessionTerminalEmitted = true;
          onError(_lastDiagnostic.startsWith('error_')
              ? _lastDiagnostic
              : 'error_recognizer_unavailable');
        }
        return;
      } catch (e) {
        debugPrint('[VOICE ERROR] Native startListening exception: $e');
        _isListeningState = false;
        if (!_sessionTerminalEmitted && sessionId == _activeSessionId) {
          _sessionTerminalEmitted = true;
          onError('error_recognizer_unavailable');
        }
        return;
      }
    }

    // Fallback path for non-Android targets
    if (_fallbackSpeech.isListening) {
      await _fallbackSpeech.cancel();
      await Future.delayed(const Duration(milliseconds: 120));
    }
    if (sessionId != _activeSessionId) return;

    debugPrint('[VOICE] Fallback plugin listening started (session=$sessionId)');
    _isListeningState = true;
    onStatusChanged('listening');

    try {
      await _fallbackSpeech.listen(
        onResult: (result) {
          if (sessionId != _activeSessionId) return;
          final words = result.recognizedWords.trim();
          debugPrint('[VOICE] Fallback snippet: "$words" (final=${result.finalResult})');
          if (words.isNotEmpty) {
            _lastTranscript = words;
            onResult(words);
          }
          if (result.finalResult) {
            _isListeningState = false;
            if (words.isNotEmpty) {
              onFinalResult?.call(words);
            }
            if (_finalResultCompleter != null && !_finalResultCompleter!.isCompleted) {
              _finalResultCompleter!.complete();
            }
            if (!_sessionTerminalEmitted) {
              _sessionTerminalEmitted = true;
              onStatusChanged('done');
            }
          }
        },
        listenOptions: stt.SpeechListenOptions(
          listenFor: const Duration(seconds: 20),
          pauseFor: const Duration(seconds: 7),
          partialResults: true,
          cancelOnError: false,
          listenMode: stt.ListenMode.dictation,
        ),
      );
    } catch (e) {
      debugPrint('[VOICE ERROR] Fallback listener exception: $e');
      _isListeningState = false;
      if (_finalResultCompleter != null && !_finalResultCompleter!.isCompleted) {
        _finalResultCompleter!.complete();
      }
      if (!_sessionTerminalEmitted && sessionId == _activeSessionId) {
        _sessionTerminalEmitted = true;
        onError(e.toString());
      }
    }
  }

  @override
  Future<void> stopListening() async {
    debugPrint('[VOICE] Stop listening requested...');
    if (_useNativeAndroidBridge) {
      if (_isListeningState) {
        try {
          await _voiceChannel.invokeMethod<bool>('stopListening');
        } catch (e) {
          debugPrint('[VOICE WARN] Native stopListening error: $e');
        }
        if (_finalResultCompleter != null && !_finalResultCompleter!.isCompleted) {
          await _finalResultCompleter!.future.timeout(
            const Duration(milliseconds: 2800),
            onTimeout: () {},
          );
        }
      }
      _isListeningState = false;
      return;
    }

    if (_fallbackSpeech.isListening) {
      await _fallbackSpeech.stop();
      if (_finalResultCompleter != null && !_finalResultCompleter!.isCompleted) {
        await _finalResultCompleter!.future.timeout(
          const Duration(milliseconds: 2000),
          onTimeout: () {},
        );
      }
    }
    _isListeningState = false;
  }

  @override
  Future<void> cancelListening() async {
    debugPrint('[VOICE] Cancel listening requested...');
    _sessionTerminalEmitted = true;
    _activeSessionId++;
    _isListeningState = false;
    if (_finalResultCompleter != null && !_finalResultCompleter!.isCompleted) {
      _finalResultCompleter!.complete();
    }
    if (_useNativeAndroidBridge) {
      try {
        await _voiceChannel.invokeMethod<bool>('cancelListening');
      } catch (_) {}
      return;
    }
    if (_fallbackSpeech.isListening) {
      await _fallbackSpeech.cancel();
    }
  }
}
