import 'dart:async';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import '../core/constants/app_constants.dart';
import '../core/permissions/permission_service.dart';
import '../core/accessibility/accessibility_utils.dart';
import '../data/database/local_database_helper.dart';
import '../services/camera_service/camera_service.dart';
import '../services/speech_service/speech_service.dart';
import '../services/tts_service/tts_service.dart';
import '../services/api_service/api_service.dart';
import '../services/notification_service/notification_service.dart';
import '../services/update_service/app_update_service.dart';
import 'assistant_orchestrator.dart';
import 'camera/camera_preview_widget.dart';
import 'tasks/task_state_machine.dart';
import 'voice/accessible_mic_button.dart';

class MainAssistanceScreen extends StatefulWidget {
  final SpeechRecognitionService? speechService;
  final TextToSpeechService? ttsService;

  const MainAssistanceScreen({
    super.key,
    this.speechService,
    this.ttsService,
  });

  @override
  State<MainAssistanceScreen> createState() => _MainAssistanceScreenState();
}

class _MainAssistanceScreenState extends State<MainAssistanceScreen> {
  late final CameraService _cameraService;
  late final TextToSpeechService _ttsService;
  late final SpeechRecognitionService _speechService;
  late final ApiService _apiService;
  late final NotificationService _notificationService;
  late final AppUpdateService _updateService;
  late final AssistantOrchestrator _orchestrator;

  MicState _micState = MicState.idle;
  String _statusText = AppConstants.audioReady;
  String _recognizedQuery = '';
  Timer? _speechTimer;
  bool _isProcessing = false;
  bool _isStartingListen = false;
  bool _backendConnected = false;
  bool _preferOffline = false;
  int _listenSessionToken = 0;
  bool _utteranceSubmittedForSession = false;
  ActiveTaskSession? _activeTask;
  AppUpdateInfo? _availableUpdate;
  bool _isCheckingUpdate = false;

  @override
  void initState() {
    super.initState();
    _cameraService = AndroidCameraService();
    _ttsService = widget.ttsService ?? AndroidTextToSpeechService();
    _speechService = widget.speechService ?? AndroidSpeechRecognitionService();
    _apiService = ApiService();
    _notificationService = NotificationService();
    _updateService = AppUpdateService();
    _orchestrator = AssistantOrchestrator(
      apiService: _apiService,
      notificationService: _notificationService,
      ttsService: _ttsService,
    );

    _initializeSystem();
  }

  Future<void> _initializeSystem() async {
    debugPrint('[APP] Initializing OmniSense assistant system...');
    final permissions = await PermissionService.requestInitialPermissions();
    final hasCam = permissions[Permission.camera] == PermissionStatus.granted;
    final hasMic = permissions[Permission.microphone] == PermissionStatus.granted;

    if (!hasCam || !hasMic) {
      debugPrint('[APP ERROR] Camera or Microphone permission denied');
      if (!mounted) return;
      setState(() {
        _micState = MicState.error;
        _statusText = 'Camera and Microphone permissions are required for OmniSense.';
      });
      await _ttsService.speak(_statusText);
      await Future.delayed(const Duration(seconds: 2));
      if (mounted && _micState == MicState.error) {
        setState(() => _micState = MicState.idle);
      }
      return;
    }

    try {
      final savedUrl = await LocalDatabaseHelper.getSetting('backend_base_url');
      if (savedUrl != null && savedUrl.trim().isNotEmpty) {
        _apiService.setCustomBaseUrl(savedUrl);
      }

      try {
        await _cameraService.initialize();
      } catch (camErr) {
        debugPrint('[APP WARN] Camera initialization skipped/failed: $camErr');
      }
      await _ttsService.initialize();
      final speechReady = await _speechService.initialize();
      debugPrint('[APP] Speech recognizer ready: $speechReady (${_speechService.lastDiagnostic})');
      await _orchestrator.initialize();

      final conn = await _apiService.checkBackendConnection();
      debugPrint('[APP] Backend connection: ${conn.diagnostic} (URL: ${conn.activeUrl})');

      if (conn.isSuccess) {
        await _orchestrator.syncWithBackend();
      }

      final expiryBanner = await _notificationService.checkAndNotifyExpiringItems(withinDays: 7);

      if (!mounted) return;
      setState(() {
        _backendConnected = conn.isSuccess;
        _micState = MicState.idle;
        _statusText = expiryBanner ??
            (conn.isSuccess
                ? 'OmniSense ready (Backend + On-Device).'
                : 'On-Device Mode Ready (Backend offline).');
      });

      await AccessibilityUtils.triggerHapticSuccess();
      unawaited(_checkForUpdatesSilently());
      await _ttsService.speak(
        expiryBanner ?? (conn.isSuccess ? 'OmniSense ready. Tap the microphone and speak.' : 'On-device offline mode ready. Tap the microphone and speak.'),
      );
    } catch (e) {
      debugPrint('[APP ERROR] System initialization exception: $e');
      if (!mounted) return;
      setState(() {
        _micState = MicState.error;
        _statusText = 'Initialization error: ${e.toString()}';
      });
      await _ttsService.speak(AppConstants.audioCameraError);
      await Future.delayed(const Duration(seconds: 2));
      if (mounted && _micState == MicState.error) {
        setState(() => _micState = MicState.idle);
      }
    }
  }

  Future<void> _handleMicButtonTap() async {
    if (_isProcessing || _isStartingListen) {
      debugPrint('[VOICE] Mic tap ignored because session transition is in progress.');
      return;
    }

    if (_micState == MicState.speaking) {
      await _ttsService.stop();
      if (mounted) {
        setState(() {
          _micState = MicState.idle;
          _statusText = AppConstants.audioReady;
        });
      }
      return;
    }

    if (_micState == MicState.listening) {
      _speechTimer?.cancel();
      if (_utteranceSubmittedForSession) return;
      debugPrint('[VOICE] Manual stop requested by user while listening.');
      await _speechService.stopListening();
      if (_utteranceSubmittedForSession) return;
      _utteranceSubmittedForSession = true;
      if (_recognizedQuery.trim().isEmpty) {
        _handleSilenceTimeout();
      } else {
        _processUserVoiceQuery();
      }
      return;
    }

    if (_micState == MicState.error) {
      setState(() {
        _micState = MicState.idle;
        _statusText = AppConstants.audioReady;
      });
    }

    _isStartingListen = true;
    try {
      // Re-verify runtime microphone permission every time before opening audio capture.
      final micPerm = await PermissionService.ensureMicrophonePermission();
      if (micPerm == MicrophonePermissionOutcome.denied) {
        debugPrint('[VOICE ERROR] Microphone permission denied.');
        if (!mounted) return;
        const msg = 'Microphone permission denied. Please allow microphone access to use voice commands.';
        setState(() {
          _micState = MicState.error;
          _statusText = msg;
        });
        await AccessibilityUtils.triggerHapticError();
        await _ttsService.speak(msg);
        if (mounted) {
          setState(() {
            _micState = MicState.idle;
            _statusText = AppConstants.audioReady;
          });
        }
        return;
      }
      if (micPerm == MicrophonePermissionOutcome.permanentlyDenied) {
        debugPrint('[VOICE ERROR] Microphone permission permanently denied.');
        if (!mounted) return;
        const msg = 'Microphone permission is denied. Please enable microphone access in app settings.';
        setState(() {
          _micState = MicState.error;
          _statusText = msg;
        });
        await AccessibilityUtils.triggerHapticError();
        await _ttsService.speak(msg);
        await openAppSettings();
        if (mounted) {
          setState(() {
            _micState = MicState.idle;
            _statusText = AppConstants.audioReady;
          });
        }
        return;
      }

      // Speak brief cue BEFORE opening the microphone and let audio focus settle so TTS does not collide with STT.
      await _ttsService.stop();
      await _ttsService.speak("I'm listening.");
      await _ttsService.stop();
      await Future.delayed(const Duration(milliseconds: 220));
      if (!mounted) return;

      _speechTimer?.cancel();
      _listenSessionToken++;
      final int myToken = _listenSessionToken;
      _utteranceSubmittedForSession = false;

      setState(() {
        _micState = MicState.listening;
        _statusText = "I'm listening...";
        _recognizedQuery = '';
      });

      await AccessibilityUtils.triggerHapticStart();

      _speechTimer = Timer(const Duration(seconds: 22), () async {
        if (myToken != _listenSessionToken || _utteranceSubmittedForSession) return;
        if (_micState == MicState.listening) {
          debugPrint('[VOICE] Max listen timeout reached (session=$myToken).');
          await _speechService.stopListening();
          if (myToken != _listenSessionToken || _utteranceSubmittedForSession) return;
          _utteranceSubmittedForSession = true;
          if (_recognizedQuery.trim().isEmpty) {
            _handleSilenceTimeout();
          } else {
            _processUserVoiceQuery();
          }
        }
      });

      await _speechService.startListening(
        onResult: (query) {
          if (myToken != _listenSessionToken) return;
          final clean = query.trim();
          if (clean.isEmpty) return;
          debugPrint('[VOICE] Transcript captured: "$clean"');
          if (mounted) {
            setState(() {
              _recognizedQuery = clean;
              _statusText = 'Heard: "$clean"';
            });
          }
        },
        onFinalResult: (finalText) {
          if (myToken != _listenSessionToken) return;
          final clean = finalText.trim();
          if (clean.isNotEmpty) {
            debugPrint('[VOICE] Final transcript locked: "$clean"');
            _recognizedQuery = clean;
            if (mounted) {
              setState(() {
                _recognizedQuery = clean;
                _statusText = 'Recognized: "$clean"';
              });
            }
          }
        },
        onStatusChanged: (status) {
          if (myToken != _listenSessionToken || _utteranceSubmittedForSession) return;
          if (status == 'ready' && mounted && _micState == MicState.listening) {
            setState(() => _statusText = "I'm listening...");
          } else if (status == 'speech_started' && mounted && _micState == MicState.listening) {
            setState(() => _statusText = 'Listening to your voice...');
          } else if (status == 'processing_speech' && mounted && _micState == MicState.listening) {
            setState(() => _statusText = 'Finalizing transcript...');
          } else if (status == 'done') {
            _speechTimer?.cancel();
            if (_micState == MicState.listening) {
              _utteranceSubmittedForSession = true;
              if (_recognizedQuery.trim().isEmpty) {
                _handleSilenceTimeout();
              } else {
                _processUserVoiceQuery();
              }
            }
          } else if (status == 'cancelled') {
            _speechTimer?.cancel();
            _utteranceSubmittedForSession = true;
            if (mounted && _micState == MicState.listening) {
              setState(() {
                _micState = MicState.idle;
                _statusText = AppConstants.audioReady;
              });
            }
          }
        },
        onError: (err) async {
          if (myToken != _listenSessionToken || _utteranceSubmittedForSession) return;
          _speechTimer?.cancel();
          if (_micState == MicState.listening) {
            _utteranceSubmittedForSession = true;
            if (_recognizedQuery.trim().isNotEmpty &&
                (err == 'error_no_match' || err == 'error_speech_timeout')) {
              _processUserVoiceQuery();
            } else if (err == 'error_no_match' || err == 'error_speech_timeout') {
              _handleSilenceTimeout();
            } else {
              _handleSpeechError(err);
            }
          }
        },
      );
    } finally {
      _isStartingListen = false;
    }
  }

  void _handleSilenceTimeout() async {
    _recognizedQuery = '';
    if (!mounted) return;
    const msg = "I couldn't hear you. Please try again.";
    setState(() {
      _micState = MicState.error;
      _statusText = msg;
    });

    await AccessibilityUtils.triggerHapticError();
    await _ttsService.speak(msg);
    if (mounted) {
      setState(() {
        _micState = MicState.idle;
        _statusText = AppConstants.audioReady;
      });
    }
  }

  String _mapSpeechErrorToUserMessage(String errorCode) {
    final code = errorCode.toLowerCase();
    if (code.contains('permission')) {
      return 'Microphone permission denied. Please allow microphone access to use voice commands.';
    }
    if (code.contains('mic_muted')) {
      return 'Your microphone is muted. Please unmute your microphone and try again.';
    }
    if (code.contains('audio')) {
      return 'Microphone is unavailable or busy in another audio session. Please try again.';
    }
    if (code.contains('network')) {
      return 'Internet connection is unavailable for speech recognition. Please check your connection and try again.';
    }
    if (code.contains('unavailable') || code.contains('client') || code.contains('server_disconnected')) {
      return 'Speech recognition service is unavailable on this device. Please ensure Google Speech Services is enabled.';
    }
    if (code.contains('language')) {
      return 'English speech recognition is not installed or supported on this device.';
    }
    if (code.contains('busy')) {
      return 'Speech recognizer is busy. Please wait a moment and try again.';
    }
    if (code.contains('no_match') || code.contains('timeout')) {
      return "I couldn't hear you. Please try again.";
    }
    return 'Speech transcription failed. Please try again.';
  }

  void _handleSpeechError(String errorDetails) async {
    _recognizedQuery = '';
    if (!mounted) return;
    final spokenMsg = _mapSpeechErrorToUserMessage(errorDetails);
    debugPrint('[VOICE ERROR] Mapped "$errorDetails" -> "$spokenMsg"');
    setState(() {
      _micState = MicState.error;
      _statusText = '$spokenMsg ($errorDetails)';
    });

    await AccessibilityUtils.triggerHapticError();
    await _ttsService.speak(spokenMsg);
    if (mounted) {
      setState(() {
        _micState = MicState.idle;
        _statusText = AppConstants.audioReady;
      });
    }
  }

  Future<void> _executePresetQuery(String query) async {
    _speechTimer?.cancel();
    await _ttsService.stop();
    await _speechService.stopListening();

    setState(() {
      _recognizedQuery = query;
      _statusText = 'Query: "$query"';
    });

    await AccessibilityUtils.triggerHapticStart();
    _processUserVoiceQuery();
  }

  void _toggleOfflineMode() async {
    setState(() {
      _preferOffline = !_preferOffline;
      _orchestrator.preferOffline = _preferOffline;
      _statusText = _preferOffline
          ? 'Switched to On-Device Offline Mode.'
          : 'Switched to Hybrid Backend + Fallback Mode.';
    });
    await _ttsService.speak(_statusText);
  }

  void _showTextInputDialog() {
    final TextEditingController textController = TextEditingController();
    showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          backgroundColor: Colors.grey.shade900,
          title: const Text('Type Query', style: TextStyle(color: Colors.cyanAccent)),
          content: TextField(
            controller: textController,
            autofocus: true,
            style: const TextStyle(color: Colors.white, fontSize: 18),
            decoration: const InputDecoration(
              hintText: 'e.g., What is in front of me?',
              hintStyle: TextStyle(color: Colors.white54),
              focusedBorder: UnderlineInputBorder(
                borderSide: BorderSide(color: Colors.cyanAccent),
              ),
            ),
            onSubmitted: (val) {
              Navigator.pop(context);
              if (val.trim().isNotEmpty) {
                _executePresetQuery(val.trim());
              }
            },
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel', style: TextStyle(color: Colors.white60)),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: Colors.cyanAccent),
              onPressed: () {
                Navigator.pop(context);
                if (textController.text.trim().isNotEmpty) {
                  _executePresetQuery(textController.text.trim());
                }
              },
              child: const Text('Submit', style: TextStyle(color: Colors.black, fontWeight: FontWeight.bold)),
            ),
          ],
        );
      },
    );
  }

  void _showServerIpDialog() {
    final TextEditingController ipController = TextEditingController(
      text: _apiService.baseUrl.replaceAll('http://', '').replaceAll(':8000', ''),
    );
    showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          backgroundColor: Colors.grey.shade900,
          title: const Text('Configure Backend Server IP', style: TextStyle(color: Colors.cyanAccent)),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'Current Active URL:\n',
                style: TextStyle(color: Colors.white70, fontSize: 14),
              ),
              Text(
                _apiService.baseUrl,
                style: const TextStyle(color: Colors.cyanAccent, fontWeight: FontWeight.bold, fontSize: 16),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: ipController,
                autofocus: true,
                style: const TextStyle(color: Colors.white, fontSize: 18),
                decoration: const InputDecoration(
                  labelText: 'Enter Backend Server IP or URL',
                  labelStyle: TextStyle(color: Colors.cyanAccent),
                  hintText: 'e.g., 192.168.1.100 or 10.0.2.2',
                  hintStyle: TextStyle(color: Colors.white54),
                  focusedBorder: UnderlineInputBorder(
                    borderSide: BorderSide(color: Colors.cyanAccent),
                  ),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel', style: TextStyle(color: Colors.white60)),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: Colors.cyanAccent),
              onPressed: () async {
                Navigator.pop(context);
                final input = ipController.text.trim();
                if (input.isNotEmpty) {
                  _apiService.setCustomBaseUrl(input);
                  await LocalDatabaseHelper.setSetting('backend_base_url', _apiService.baseUrl);
                  final conn = await _apiService.checkBackendConnection();
                  if (conn.isSuccess) {
                    await _orchestrator.syncWithBackend();
                  }
                  if (mounted) {
                    setState(() {
                      _backendConnected = conn.isSuccess;
                      _statusText = conn.isSuccess
                          ? 'Backend: Connected (${conn.activeUrl})'
                          : 'On-Device Mode (${conn.diagnostic})';
                    });
                  }
                  await _ttsService.speak(conn.isSuccess ? 'Backend Connected' : 'Using on-device mode');
                }
              },
              child: const Text('Save IP', style: TextStyle(color: Colors.black, fontWeight: FontWeight.bold)),
            ),
          ],
        );
      },
    );
  }

  Future<void> _checkForUpdatesSilently() async {
    try {
      final info = await _updateService.checkForUpdate(
        backendBaseUrl: _backendConnected ? _apiService.baseUrl : null,
      );
      if (!mounted) return;
      if (info.hasUpdate) {
        setState(() {
          _availableUpdate = info;
        });
        await _showUpdateDialog(info);
      }
    } catch (_) {
      // Never disrupt offline startup if network is unavailable.
    }
  }

  Future<void> _checkAndPromptForUpdate({bool interactive = true}) async {
    if (_isCheckingUpdate) return;
    _isCheckingUpdate = true;
    if (interactive && mounted) {
      setState(() => _statusText = 'Checking online for app updates...');
    }
    try {
      final info = await _updateService.checkForUpdate(
        backendBaseUrl: _backendConnected ? _apiService.baseUrl : null,
      );
      if (!mounted) return;
      setState(() {
        _availableUpdate = info.hasUpdate ? info : null;
        _statusText = info.statusMessage;
      });
      if (info.hasUpdate) {
        await _ttsService.speak(info.statusMessage);
        if (mounted) {
          await _showUpdateDialog(info);
        }
      } else if (interactive) {
        await _ttsService.speak(info.statusMessage);
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(info.statusMessage)),
          );
        }
      }
    } finally {
      _isCheckingUpdate = false;
    }
  }

  Future<void> _showUpdateDialog(AppUpdateInfo info) async {
    double progress = 0.0;
    bool isDownloading = false;
    String? feedbackMsg;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            return AlertDialog(
              backgroundColor: const Color(0xFF1A1A1A),
              title: Text(
                'Update v${info.latestVersion} Available',
                style: const TextStyle(color: Color(0xFF00E676), fontWeight: FontWeight.bold),
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Installed: v${info.currentVersion}\nAvailable: v${info.latestVersion}',
                    style: const TextStyle(color: Colors.white70, fontSize: 14),
                  ),
                  if (info.releaseNotes.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Text(
                      info.releaseNotes.length > 260
                          ? '${info.releaseNotes.substring(0, 260)}...'
                          : info.releaseNotes,
                      style: const TextStyle(color: Colors.white60, fontSize: 13),
                    ),
                  ],
                  if (isDownloading) ...[
                    const SizedBox(height: 14),
                    LinearProgressIndicator(
                      value: progress > 0 ? progress : null,
                      color: const Color(0xFF00E676),
                      backgroundColor: Colors.white24,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      progress > 0
                          ? 'Downloading update: ${(progress * 100).round()}%'
                          : 'Downloading update...',
                      style: const TextStyle(color: Colors.cyanAccent, fontSize: 13),
                    ),
                  ],
                  if (feedbackMsg != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      feedbackMsg!,
                      style: const TextStyle(color: Colors.amberAccent, fontSize: 13),
                    ),
                  ],
                ],
              ),
              actions: [
                TextButton(
                  onPressed: isDownloading ? null : () => Navigator.pop(dialogCtx),
                  child: const Text('Later', style: TextStyle(color: Colors.white60)),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF00E676)),
                  onPressed: isDownloading
                      ? null
                      : () async {
                          setDialogState(() {
                            isDownloading = true;
                            progress = 0.0;
                            feedbackMsg = null;
                          });
                          final res = await _updateService.downloadAndInstallUpdate(
                            info,
                            onProgress: (p) {
                              if (ctx.mounted) {
                                setDialogState(() => progress = p);
                              }
                            },
                          );
                          if (ctx.mounted) {
                            setDialogState(() {
                              isDownloading = false;
                              feedbackMsg = res.message;
                            });
                          }
                          await _ttsService.speak(res.message);
                          if (res.success && dialogCtx.mounted) {
                            Navigator.pop(dialogCtx);
                          }
                        },
                  child: const Text(
                    'Download & Install',
                    style: TextStyle(color: Colors.black, fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _processUserVoiceQuery() async {
    _speechTimer?.cancel();
    if (_isProcessing) return;
    _isProcessing = true;

    try {
      final String submittedQuery = _recognizedQuery.trim();
      _recognizedQuery = '';
      if (submittedQuery.isEmpty) {
        _isProcessing = false;
        _handleSilenceTimeout();
        return;
      }

      debugPrint('[VOICE] Submitting recognized command to processor: "$submittedQuery"');
      setState(() {
        _micState = MicState.processing;
        _statusText = 'Your command was recognized: "$submittedQuery"';
      });
      await _ttsService.speak("Your command was recognized. I'm processing your request.");

      final frame = await _cameraService.captureCurrentFrame();

      Uint8List? imageBytes;
      String? imagePath;
      if (frame != null && frame.bytes.isNotEmpty) {
        if (frame.qualityResult.isUsable) {
          imageBytes = frame.bytes;
          imagePath = frame.imageFile?.path;
        } else if (_orchestrator.pendingAction == null) {
          // Do not let a dark/covered lens block voice memory, expiry, or text-only commands!
          final quickRoute = await _orchestrator.adaptiveRouter.routeQuery(submittedQuery);
          final visionDependent = quickRoute.intentResult.intent.name == 'sceneDescription' ||
              quickRoute.intentResult.intent.name == 'documentReading' ||
              quickRoute.intentResult.intent.name == 'medicineReading' ||
              quickRoute.intentResult.intent.name == 'foodLabelReading' ||
              quickRoute.intentResult.intent.name == 'billReading' ||
              quickRoute.intentResult.intent.name == 'changeDetection' ||
              quickRoute.intentResult.intent.name == 'hazardQuery';
          if (visionDependent) {
            final qualityMessage = frame.qualityResult.diagnosticMessage;
            setState(() {
              _micState = MicState.error;
              _statusText = qualityMessage;
            });
            await AccessibilityUtils.triggerHapticError();
            await _ttsService.speak(qualityMessage);
            if (mounted) {
              setState(() {
                _micState = MicState.idle;
                _statusText = AppConstants.audioReady;
              });
            }
            return;
          }
        }
      }

      setState(() {
        _micState = MicState.generatingResponse;
        _statusText = 'Processing "$submittedQuery"...';
      });

      final dispatchResult = await _orchestrator.handleQuery(
        query: submittedQuery,
        imageBytes: imageBytes,
        imagePath: imagePath,
      );

      final String responseText = dispatchResult.responseText;

      setState(() {
        if (_preferOffline) {
          _backendConnected = false;
        } else if (dispatchResult.usedOfflineFallback) {
          _backendConnected = false;
        } else if (dispatchResult.intent != 'APP_CONTROL' && !dispatchResult.clarificationRequested) {
          _backendConnected = true;
        }
        _activeTask = dispatchResult.activeTask;
        _micState = dispatchResult.success ? MicState.speaking : MicState.error;
        _statusText = responseText;
      });

      if (dispatchResult.success) {
        await AccessibilityUtils.triggerHapticSuccess();
      } else {
        await AccessibilityUtils.triggerHapticError();
      }
      await _ttsService.speak(responseText);

      if (mounted &&
          dispatchResult.intent == 'APP_CONTROL' &&
          (submittedQuery.toLowerCase().contains('update') ||
              submittedQuery.toLowerCase().contains('latest version'))) {
        unawaited(_checkAndPromptForUpdate(interactive: true));
      }

      if (mounted) {
        setState(() {
          _micState = MicState.idle;
          _statusText = responseText;
        });
      }
    } catch (e, stackTrace) {
      debugPrint('[ERROR] Exception during query processing: $e\n$stackTrace');
      if (mounted) {
        setState(() {
          _micState = MicState.error;
          _statusText = 'Error processing query: ${e.toString()}';
        });
        await AccessibilityUtils.triggerHapticError();
        await _ttsService.speak('An error occurred while processing your request.');
        await Future.delayed(const Duration(seconds: 1));
        if (mounted) {
          setState(() {
            _micState = MicState.idle;
            _statusText = AppConstants.audioReady;
          });
        }
      }
    } finally {
      _isProcessing = false;
    }
  }

  @override
  void dispose() {
    _speechTimer?.cancel();
    _speechService.cancelListening();
    _cameraService.dispose();
    _ttsService.dispose();
    super.dispose();
  }

  Widget _buildQuickQueryChip(String label, IconData icon, VoidCallback onTap) {
    return ActionChip(
      avatar: Icon(icon, color: Colors.cyanAccent, size: 18),
      label: Text(label, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
      backgroundColor: Colors.grey.shade900,
      side: BorderSide(color: Colors.cyanAccent.withValues(alpha: 0.4)),
      onPressed: onTap,
    );
  }

  @override
  Widget build(BuildContext context) {
    final modeLabel = _preferOffline
        ? 'On-Device (Offline)'
        : (_backendConnected ? 'Hybrid Online' : 'On-Device Fallback');

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: const Text(
          AppConstants.appName,
          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 22),
        ),
        centerTitle: true,
        backgroundColor: Colors.black,
        foregroundColor: Colors.cyanAccent,
        elevation: 0,
        actions: [
          IconButton(
            icon: Icon(_preferOffline ? Icons.cloud_off : Icons.cloud_done, size: 24),
            tooltip: modeLabel,
            onPressed: _toggleOfflineMode,
          ),
          IconButton(
            icon: const Icon(Icons.wifi_tethering, size: 24),
            tooltip: 'Configure Backend Server IP',
            onPressed: _showServerIpDialog,
          ),
          IconButton(
            icon: const Icon(Icons.keyboard, size: 24),
            tooltip: 'Type Query',
            onPressed: _showTextInputDialog,
          ),
          IconButton(
            icon: Icon(
              Icons.system_update,
              size: 24,
              color: _availableUpdate != null ? const Color(0xFF00E676) : null,
            ),
            tooltip: _availableUpdate != null
                ? 'Update v${_availableUpdate!.latestVersion} Available'
                : 'Check for App Update',
            onPressed: () => _checkAndPromptForUpdate(interactive: true),
          ),
          IconButton(
            icon: const Icon(Icons.refresh, size: 24),
            tooltip: 'Re-initialize Camera and Sensors',
            onPressed: _initializeSystem,
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            // Camera Stream Section (Top Half)
            Expanded(
              flex: 5,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  ClipRRect(
                    borderRadius: const BorderRadius.only(
                      bottomLeft: Radius.circular(24),
                      bottomRight: Radius.circular(24),
                    ),
                    child: AccessibilityCameraPreview(
                      controller: _cameraService.controller,
                      isInitialized: _cameraService.isInitialized,
                    ),
                  ),
                  Positioned(
                    top: 10,
                    right: 12,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.72),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          color: _backendConnected && !_preferOffline
                              ? const Color(0xFF00E676)
                              : Colors.amberAccent,
                        ),
                      ),
                      child: Text(
                        modeLabel,
                        style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600),
                      ),
                    ),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 8),

            // Active Multi-Step Task Guidance Banner
            if (_activeTask != null && _activeTask!.isActive)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  decoration: BoxDecoration(
                    color: Colors.cyanAccent.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: Colors.cyanAccent),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.assistant_navigation, color: Colors.cyanAccent, size: 20),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Task: ${_activeTask!.taskType.name} (Step ${_activeTask!.stepIndex})',
                          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 14),
                        ),
                      ),
                      TextButton(
                        onPressed: () => _executePresetQuery('next step'),
                        child: const Text('Next', style: TextStyle(color: Colors.cyanAccent)),
                      ),
                      TextButton(
                        onPressed: () => _executePresetQuery('cancel task'),
                        child: const Text('Cancel', style: TextStyle(color: Colors.redAccent)),
                      ),
                    ],
                  ),
                ),
              ),

            // Live Accessibility Status Text Banner
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: InkWell(
                onTap: _showTextInputDialog,
                borderRadius: BorderRadius.circular(12),
                child: Semantics(
                  liveRegion: true,
                  hint: 'Tap to type query manually if needed',
                  child: Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.grey.shade900,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Colors.cyanAccent.withValues(alpha: 0.3)),
                    ),
                    child: Text(
                      _statusText,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
              ),
            ),

            const SizedBox(height: 8),

            // Quick Preset Action Bar
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  _buildQuickQueryChip(
                    'What is in front of me?',
                    Icons.search,
                    () => _executePresetQuery('What is in front of me?'),
                  ),
                  const SizedBox(width: 8),
                  _buildQuickQueryChip(
                    'Read text',
                    Icons.document_scanner,
                    () => _executePresetQuery('Read this document'),
                  ),
                  const SizedBox(width: 8),
                  _buildQuickQueryChip(
                    'Find my keys',
                    Icons.vpn_key,
                    () => _executePresetQuery('Where did I keep my keys?'),
                  ),
                  const SizedBox(width: 8),
                  _buildQuickQueryChip(
                    'Hazard check',
                    Icons.warning_amber,
                    () => _executePresetQuery('Check for trip hazards in my path'),
                  ),
                  const SizedBox(width: 8),
                  _buildQuickQueryChip(
                    'What changed?',
                    Icons.compare,
                    () => _executePresetQuery('What changed in the room since earlier?'),
                  ),
                  const SizedBox(width: 8),
                  _buildQuickQueryChip(
                    'Expiring soon?',
                    Icons.event_available,
                    () => _executePresetQuery('What medicines expire this week?'),
                  ),
                  const SizedBox(width: 8),
                  _buildQuickQueryChip(
                    'Morning routine',
                    Icons.checklist,
                    () => _executePresetQuery('Start my morning indoor check'),
                  ),
                  const SizedBox(width: 8),
                  _buildQuickQueryChip(
                    'Type Query',
                    Icons.keyboard,
                    _showTextInputDialog,
                  ),
                ],
              ),
            ),

            const SizedBox(height: 8),

            // Voice First Push-to-Talk Interactive Mic Section (Bottom Half)
            Expanded(
              flex: 5,
              child: Center(
                child: AccessibleMicButton(
                  state: _micState,
                  statusText: _statusText,
                  onPressed: _handleMicButtonTap,
                ),
              ),
            ),

            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }
}
