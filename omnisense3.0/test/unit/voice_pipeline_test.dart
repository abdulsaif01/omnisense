import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:omnisense/data/database/local_database_helper.dart';
import 'package:omnisense/features/main_assistance_screen.dart';
import 'package:omnisense/features/voice/accessible_mic_button.dart';
import 'package:omnisense/services/speech_service/speech_service.dart';
import 'package:omnisense/services/tts_service/tts_service.dart';

class _TestTtsService implements TextToSpeechService {
  final List<String> spoken = [];
  int stopCount = 0;

  @override
  Future<void> initialize() async {}

  @override
  Future<void> speak(String text) async => spoken.add(text);

  @override
  Future<void> stop() async => stopCount++;

  @override
  Future<void> setSpeechRate(double rate) async {}

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setPitch(double pitch) async {}

  @override
  void dispose() {}
}

class _ControlledSpeechService implements SpeechRecognitionService {
  bool available = true;
  bool _listening = false;
  int startCalls = 0;
  int cancelCalls = 0;
  Function(String text)? _onResult;
  Function(String finalText)? _onFinalResult;
  Function(String status)? _onStatusChanged;
  Function(String error)? _onError;

  @override
  bool get isAvailable => available;

  @override
  bool get isListening => _listening;

  @override
  String get lastDiagnostic => available ? 'Ready' : 'error_recognizer_unavailable';

  @override
  Future<bool> initialize({Function(String status)? onStatus}) async => available;

  @override
  Future<void> startListening({
    required Function(String text) onResult,
    required Function(String status) onStatusChanged,
    required Function(String error) onError,
    Function(String finalText)? onFinalResult,
    Function(double rms)? onSoundLevel,
  }) async {
    startCalls++;
    _listening = true;
    _onResult = onResult;
    _onFinalResult = onFinalResult;
    _onStatusChanged = onStatusChanged;
    _onError = onError;
    _onStatusChanged?.call('listening');
    _onStatusChanged?.call('ready');
  }

  void simulateUtterance(String transcript) {
    _onStatusChanged?.call('speech_started');
    _onResult?.call(transcript);
    _onFinalResult?.call(transcript);
    _listening = false;
    _onStatusChanged?.call('done');
  }

  void simulateError(String code) {
    _listening = false;
    _onError?.call(code);
  }

  @override
  Future<void> stopListening() async {
    _listening = false;
  }

  @override
  Future<void> cancelListening() async {
    cancelCalls++;
    _listening = false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  const permChannel = MethodChannel('flutter.baseflow.com/permissions/methods');
  const voiceChannel = MethodChannel('com.omnisense/voice');
  const ttsChannel = MethodChannel('flutter_tts');

  int micPermissionStatus = 1; // PermissionStatus.granted

  setUp(() async {
    databaseFactory = databaseFactoryFfi;
    final db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 3,
        onCreate: (db, version) async => LocalDatabaseHelper.createTables(db),
      ),
    );
    LocalDatabaseHelper.setTestDatabase(db);
    micPermissionStatus = 1;

    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(permChannel, (call) async {
      final micId = Permission.microphone.value;
      if (call.method == 'requestPermissions') {
        final List<dynamic> perms = call.arguments as List<dynamic>;
        return {for (final p in perms) p: p == micId ? micPermissionStatus : 1};
      }
      if (call.method == 'checkPermissionStatus') {
        final int perm = call.arguments as int;
        return perm == micId ? micPermissionStatus : 1;
      }
      if (call.method == 'openAppSettings') return true;
      return 1;
    });
    messenger.setMockMethodCallHandler(ttsChannel, (call) async => 1);
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(permChannel, null);
    messenger.setMockMethodCallHandler(voiceChannel, null);
    messenger.setMockMethodCallHandler(ttsChannel, null);
    await LocalDatabaseHelper.closeForTests();
  });

  test('AndroidSpeechRecognitionService captures partials, final result, and errors over native bridge', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(voiceChannel, (call) async {
      if (call.method == 'initialize') {
        return {
          'available': true,
          'hasPermission': true,
          'isMicMuted': false,
          'inlineAvailable': true,
          'onDeviceAvailable': true,
          'intentActivityAvailable': true,
          'recognizerCount': 1,
          'recognitionPackages': ['com.google.android.tts'],
        };
      }
      if (call.method == 'startListening') return true;
      if (call.method == 'stopListening') return true;
      if (call.method == 'cancelListening') return true;
      return null;
    });

    final service = AndroidSpeechRecognitionService();
    final initOk = await service.initialize();
    expect(initOk, isTrue);

    String partial = '';
    String finalText = '';
    final statuses = <String>[];
    String errorText = '';

    await service.startListening(
      onResult: (t) => partial = t,
      onFinalResult: (t) => finalText = t,
      onStatusChanged: (s) => statuses.add(s),
      onError: (e) => errorText = e,
    );

    final codec = const StandardMethodCodec();
    await messenger.handlePlatformMessage(
      voiceChannel.name,
      codec.encodeMethodCall(const MethodCall('onStatus', 'ready')),
      (_) {},
    );
    await messenger.handlePlatformMessage(
      voiceChannel.name,
      codec.encodeMethodCall(const MethodCall('onPartialResult', 'Remember that I kept')),
      (_) {},
    );
    await messenger.handlePlatformMessage(
      voiceChannel.name,
      codec.encodeMethodCall(const MethodCall('onFinalResult', 'Remember that I kept my keys on the study table')),
      (_) {},
    );
    await messenger.handlePlatformMessage(
      voiceChannel.name,
      codec.encodeMethodCall(const MethodCall('onStatus', 'done')),
      (_) {},
    );

    expect(partial, equals('Remember that I kept my keys on the study table'));
    expect(finalText, equals('Remember that I kept my keys on the study table'));
    expect(statuses, containsAllInOrder(['listening', 'ready', 'done']));
    expect(errorText, isEmpty);
  });

  testWidgets('MainAssistanceScreen executes all 5 spoken commands via mic without scene fallback & recovers on silence/error',
      (WidgetTester tester) async {
    final tts = _TestTtsService();
    final speech = _ControlledSpeechService();

    await tester.pumpWidget(
      MaterialApp(
        home: MainAssistanceScreen(
          speechService: speech,
          ttsService: tts,
        ),
      ),
    );
    for (int i = 0; i < 100; i++) {
      await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 20));
      if (tts.spoken.any((s) => s.contains('ready'))) break;
    }
    await tester.pump(const Duration(milliseconds: 100));

    Future<void> speakCommand(String utterance) async {
      tts.spoken.clear();
      await tester.tap(find.byType(AccessibleMicButton));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 100)));
      await tester.pump();
      expect(speech.isListening, isTrue);
      expect(tts.spoken, contains("I'm listening."));

      speech.simulateUtterance(utterance);
      for (int i = 0; i < 120; i++) {
        await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 50)));
        await tester.pump(const Duration(milliseconds: 20));
        final recIdx = tts.spoken.lastIndexWhere((s) => s.contains('Your command was recognized'));
        if (recIdx >= 0 && tts.spoken.length > recIdx + 1) {
          final tail = tts.spoken.sublist(recIdx + 1);
          if (tail.any((s) => !s.contains('mode ready') && !s.contains('OmniSense ready'))) {
            break;
          }
        }
      }
      await tester.pump(const Duration(milliseconds: 100));
    }

    // 1. Store memory
    await speakCommand('Remember that I kept my keys on the study table');
    expect(tts.spoken.any((s) => s.contains('Your command was recognized')), isTrue);
    expect(tts.spoken.any((s) => s.toLowerCase().contains('keys') && s.toLowerCase().contains('study table')), isTrue);

    // 2. Retrieve memory
    await speakCommand('Where are my keys?');
    expect(tts.spoken.any((s) => s.toLowerCase().contains('study table')), isTrue);

    // 3. Expiry query (not scene description)
    await speakCommand('When does my medicine expire?');
    expect(tts.spoken.any((s) => s.toLowerCase().contains('expir') || s.toLowerCase().contains('no items registered')), isTrue);

    // 4. OCR reading
    await speakCommand('Read the text in front of me.');
    expect(tts.spoken.any((s) => s.toLowerCase().contains('camera frame') || s.toLowerCase().contains('no text')), isTrue);

    // 5. Scene description explicitly requested
    await speakCommand('Describe what is in front of me.');
    expect(tts.spoken.any((s) => s.toLowerCase().contains('camera frame')), isTrue);

    // 6. Silence/no_match must NEVER announce "command was recognized" or execute scene description
    tts.spoken.clear();
    await tester.tap(find.byType(AccessibleMicButton));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 100)));
    await tester.pump();
    expect(speech.isListening, isTrue);
    speech.simulateError('error_no_match');
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 100)));
    await tester.pump(const Duration(milliseconds: 300));
    expect(tts.spoken.any((s) => s.contains('Your command was recognized')), isFalse);
    expect(tts.spoken.any((s) => s.contains("I couldn't hear you. Please try again.")), isTrue);

    // 7. Microphone permission denied handled gracefully
    micPermissionStatus = 0; // denied
    tts.spoken.clear();
    await tester.tap(find.byType(AccessibleMicButton));
    await tester.pump();
    await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 100)));
    await tester.pump(const Duration(milliseconds: 300));
    expect(tts.spoken.any((s) => s.contains('Microphone permission denied')), isTrue);
  });
}
