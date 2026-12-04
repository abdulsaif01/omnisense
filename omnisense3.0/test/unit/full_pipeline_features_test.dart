import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:omnisense/core/constants/app_constants.dart';
import 'package:omnisense/data/database/local_database_helper.dart';
import 'package:omnisense/features/assistant_orchestrator.dart';
import 'package:omnisense/features/expiry/expiry_intelligence_engine.dart';
import 'package:omnisense/features/intent/adaptive_router.dart';
import 'package:omnisense/features/memory/visual_memory_engine.dart';
import 'package:omnisense/features/ocr/on_device_ocr_service.dart';
import 'package:omnisense/features/tasks/task_state_machine.dart';
import 'package:omnisense/features/vision/change_detection_engine.dart';
import 'package:omnisense/ml/intent_classifier/intent_classifier_interface.dart';
import 'package:omnisense/ml/object_detector/mobile_object_detector.dart';
import 'package:omnisense/ml/object_detector/object_detector_interface.dart';
import 'package:omnisense/services/api_service/api_service.dart';
import 'package:omnisense/services/notification_service/notification_service.dart';
import 'package:omnisense/services/tts_service/tts_service.dart';

class FakeTtsService implements TextToSpeechService {
  bool stopped = false;
  double rate = 0.5;
  double volume = 1.0;
  final List<String> spoken = [];

  @override
  Future<void> initialize() async {}

  @override
  Future<void> speak(String text) async => spoken.add(text);

  @override
  Future<void> stop() async => stopped = true;

  @override
  Future<void> setSpeechRate(double r) async => rate = r;

  @override
  Future<void> setVolume(double v) async => volume = v;

  @override
  Future<void> setPitch(double pitch) async {}

  @override
  void dispose() {}
}

class FakeObjectDetector implements ObjectDetectionService {
  List<Detection> nextDetections = const [];

  @override
  Future<void> initialize() async {}

  @override
  Future<List<Detection>> detect(Uint8List imageBytes) async => nextDetections;

  @override
  void dispose() {}
}

class FakeOcrService extends OnDeviceOcrService {
  String nextText = '';

  @override
  Future<void> initialize() async {}

  @override
  Future<String> extractTextFromBytes(Uint8List imageBytes, {String? filePath}) async => nextText;
}

class StubIntentClassifier implements IntentClassifier {
  IntentResult nextResult;

  StubIntentClassifier(this.nextResult);

  @override
  Future<void> initialize() async {}

  @override
  Future<IntentResult> classify(String userQuery) async => nextResult;
}

Uint8List _makeSolidJpeg(int r, int g, int b) {
  final image = img.Image(width: 64, height: 64);
  img.fill(image, color: img.ColorRgb8(r, g, b));
  return Uint8List.fromList(img.encodeJpg(image));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  setUp(() async {
    databaseFactory = databaseFactoryFfi;
    final db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 2,
        onCreate: (db, version) async => LocalDatabaseHelper.createTables(db),
      ),
    );
    LocalDatabaseHelper.setTestDatabase(db);
  });

  tearDown(() async {
    await LocalDatabaseHelper.closeForTests();
  });

  group('SQLite Persistence: Visual Memory & Expiry & Change Detection', () {
    test('VisualMemoryEngine stores, retrieves by keyword & cosine similarity, and clears', () async {
      await VisualMemoryEngine.storeObjectMemory(
        objectName: 'keys',
        userDefinedName: 'house keys',
        locationContext: 'study table',
        embedding: const [0.9, 0.1, 0.0, 0.0],
      );

      final byKeyword = await VisualMemoryEngine.retrieveObjectLocation('Where are my house keys?');
      expect(byKeyword, contains('study table'));

      final byCosine = await VisualMemoryEngine.retrieveObjectLocation(
        'unknown query',
        queryEmbedding: const [0.89, 0.11, 0.0, 0.0],
      );
      expect(byCosine, contains('house keys'));
      expect(byCosine, contains('study table'));

      final cleared = await VisualMemoryEngine.clearAllMemories();
      expect(cleared, equals(1));
      expect(await VisualMemoryEngine.listAllMemories(), isEmpty);
    });

    test('ExpiryIntelligenceEngine parses multiple date formats and alerts expiring soon', () async {
      final refToday = DateTime(2026, 11, 26);
      expect(ExpiryIntelligenceEngine.parseExpiryDate('12/2027'), equals(DateTime(2027, 12, 31)));
      expect(ExpiryIntelligenceEngine.parseExpiryDate('2026-11-29'), equals(DateTime(2026, 11, 29)));
      expect(ExpiryIntelligenceEngine.parseExpiryDate('Dec 2026'), equals(DateTime(2026, 12, 31)));

      await ExpiryIntelligenceEngine.storeExpiryRecord(
        item: 'Milk',
        category: 'food_label',
        expiryDate: '2026-11-28',
      );
      await ExpiryIntelligenceEngine.storeExpiryRecord(
        item: 'Paracetamol',
        category: 'medicine',
        expiryDate: '12/2027',
      );

      final soon = await ExpiryIntelligenceEngine.getExpiringSoon(withinDays: 7, today: refToday);
      expect(soon.length, equals(1));
      expect(soon.first.item, equals('Milk'));

      final msg = await ExpiryIntelligenceEngine.processExpiryQuery('What expires soon?', today: refToday);
      expect(msg, contains('Milk'));
      expect(msg, isNot(contains('Paracetamol')));
    });

    test('ChangeDetectionEngine detects added, removed, moved objects and visual diff', () async {
      final jpegLight = _makeSolidJpeg(230, 230, 230);
      final sigLight = ChangeDetectionEngine.computeGridSignature(jpegLight);
      final baseDets = [
        const Detection(
          label: 'bottle',
          confidence: 0.9,
          boundingBox: BoundingBox(left: 0.1, top: 0.4, right: 0.2, bottom: 0.7),
        ),
        const Detection(
          label: 'cup',
          confidence: 0.88,
          boundingBox: BoundingBox(left: 0.45, top: 0.45, right: 0.55, bottom: 0.6),
        ),
      ];

      final r1 = await ChangeDetectionEngine.compareWithBaseline(
        currentDetections: baseDets,
        currentGridSignature: sigLight,
      );
      expect(r1.hasBaseline, isFalse);

      final jpegDark = _makeSolidJpeg(40, 40, 40);
      final sigDark = ChangeDetectionEngine.computeGridSignature(jpegDark);
      final curDets = [
        const Detection(
          label: 'bottle',
          confidence: 0.91,
          boundingBox: BoundingBox(left: 0.75, top: 0.4, right: 0.88, bottom: 0.7),
        ),
        const Detection(
          label: 'cell phone',
          confidence: 0.93,
          boundingBox: BoundingBox(left: 0.45, top: 0.45, right: 0.55, bottom: 0.6),
        ),
      ];

      final r2 = await ChangeDetectionEngine.compareWithBaseline(
        currentDetections: curDets,
        currentGridSignature: sigDark,
      );
      expect(r2.hasBaseline, isTrue);
      expect(r2.added, contains('cell phone'));
      expect(r2.removed, contains('cup'));
      expect(r2.moved.length, equals(1));
      expect(r2.moved.first.label, equals('bottle'));
      expect(r2.visualDiffScore, greaterThan(0.5));
    });
  });

  group('On-Device YOLOv8 TFLite Output Decoder & NMS', () {
    test('Decodes [1, 84, 3] tensor, runs NMS, and normalizes coordinates', () {
      // 3 anchors, 84 channels (4 box + 80 classes). Class 39 = bottle, Class 67 = cell phone.
      const int numAnchors = 3;
      const int numChannels = 84;
      final flat = List<double>.filled(numChannels * numAnchors, 0.0);

      void setAnchor(int a, double cx, double cy, double w, double h, int cls, double score) {
        flat[0 * numAnchors + a] = cx;
        flat[1 * numAnchors + a] = cy;
        flat[2 * numAnchors + a] = w;
        flat[3 * numAnchors + a] = h;
        flat[(4 + cls) * numAnchors + a] = score;
      }

      // Two overlapping bottles -> NMS should keep only higher confidence (0.92)
      setAnchor(0, 160, 160, 80, 120, 39, 0.92);
      setAnchor(1, 164, 162, 78, 118, 39, 0.70);
      // Distinct cell phone at upper right
      setAnchor(2, 260, 60, 50, 70, 67, 0.85);

      final dets = MobileObjectDetector.decodeYoloOutput(
        outputFlat: flat,
        outputShape: const [1, numChannels, numAnchors],
        labels: List.generate(80, (i) => i == 39 ? 'bottle' : (i == 67 ? 'cell phone' : 'cls_$i')),
      );

      expect(dets.length, equals(2));
      expect(dets[0].label, equals('bottle'));
      expect(dets[0].confidence, equals(0.92));
      expect(dets[1].label, equals('cell phone'));
      expect(dets[1].boundingBox.spatialLocation, equals('upper-right'));
    });
  });

  group('Notifications & Multi-Step Task State Machine', () {
    test('NotificationService schedules 3d/1d/0d reminders for future expiry date', () async {
      final notif = NotificationService();
      final count = await notif.scheduleExpiryReminders(
        itemName: 'Eye Drops',
        rawExpiryDate: '2026-12-15',
        nowOverride: DateTime(2026, 12, 1, 8, 0),
      );
      expect(count, equals(3));
      expect(notif.scheduledLog.length, equals(3));
      expect(notif.scheduledLog.first.body, contains('Eye Drops'));
    });

    test('TaskStateMachine runs multi-step guided search to completion', () async {
      await VisualMemoryEngine.storeObjectMemory(
        objectName: 'bottle',
        userDefinedName: 'bottle',
        locationContext: 'kitchen counter',
        embedding: const [0.1, 0.2],
      );

      final tm = TaskStateMachine();
      // Step 1: Not in view -> provides memory hint + pan instruction
      final s1 = await tm.startOrAdvance(
        query: 'Help me find my bottle',
        detections: const [],
        rawOcrText: '',
      );
      expect(s1.isComplete, isFalse);
      expect(s1.responseText, contains('kitchen counter'));

      // Step 2: Bottle spotted at left edge -> asks user to turn left
      final s2 = await tm.startOrAdvance(
        query: 'next step',
        detections: const [
          Detection(
            label: 'bottle',
            confidence: 0.9,
            boundingBox: BoundingBox(left: 0.05, top: 0.35, right: 0.20, bottom: 0.65),
          ),
        ],
        rawOcrText: '',
      );
      expect(s2.isComplete, isFalse);
      expect(s2.responseText, contains('Turn slightly left'));

      // Step 3: Centered & close -> completes task
      final s3 = await tm.startOrAdvance(
        query: 'next step',
        detections: const [
          Detection(
            label: 'bottle',
            confidence: 0.95,
            boundingBox: BoundingBox(left: 0.35, top: 0.25, right: 0.65, bottom: 0.75),
          ),
        ],
        rawOcrText: '',
      );
      expect(s3.isComplete, isTrue);
      expect(s3.responseText, contains('Target confirmed'));
      expect(tm.hasActiveTask, isFalse);
    });
  });

  group('AssistantOrchestrator: Adaptive Routing, Offline Fallback & Online Sync', () {
    test('Low confidence intent triggers clarification without hitting backend', () async {
      bool backendCalled = false;
      final client = MockClient((_) async {
        backendCalled = true;
        return http.Response('{}', 200);
      });
      final clf = StubIntentClassifier(
        const IntentResult(
          intent: IntentCategory.documentReading,
          rawIntentLabel: 'DOCUMENT_READING',
          probability: 0.32,
          confidenceLevel: 'LOW',
        ),
      );

      final orchestrator = AssistantOrchestrator(
        adaptiveRouter: AdaptiveRouter(classifier: clf),
        apiService: ApiService(customBaseUrl: 'http://localhost:8000', client: client),
        objectDetector: FakeObjectDetector(),
        onDeviceOcrService: FakeOcrService(),
        ttsService: FakeTtsService(),
      );

      final res = await orchestrator.handleQuery(query: 'check this');
      expect(backendCalled, isFalse);
      expect(res.clarificationRequested, isTrue);
      expect(res.responseText, contains('read text'));
    });

    test('APP_CONTROL executes locally with zero network latency', () async {
      final tts = FakeTtsService();
      final clf = StubIntentClassifier(
        const IntentResult(
          intent: IntentCategory.appControl,
          rawIntentLabel: 'APP_CONTROL',
          probability: 0.95,
          confidenceLevel: 'HIGH',
        ),
      );
      final orchestrator = AssistantOrchestrator(
        adaptiveRouter: AdaptiveRouter(classifier: clf),
        apiService: ApiService(
          customBaseUrl: 'http://localhost:8000',
          client: MockClient((_) async => throw http.ClientException('offline')),
        ),
        objectDetector: FakeObjectDetector(),
        onDeviceOcrService: FakeOcrService(),
        ttsService: tts,
      );

      final res = await orchestrator.handleQuery(query: 'Stop speaking');
      expect(res.success, isTrue);
      expect(tts.stopped, isTrue);
    });

    test('Gracefully falls back to on-device YOLO + OCR when backend is offline', () async {
      final offlineClient = MockClient((_) async => throw http.ClientException('Connection refused'));
      final clf = StubIntentClassifier(
        const IntentResult(
          intent: IntentCategory.sceneDescription,
          rawIntentLabel: 'SCENE_DESCRIPTION',
          probability: 0.94,
          confidenceLevel: 'HIGH',
        ),
      );
      final detector = FakeObjectDetector()
        ..nextDetections = const [
          Detection(
            label: 'chair',
            confidence: 0.91,
            boundingBox: BoundingBox(left: 0.4, top: 0.4, right: 0.6, bottom: 0.6),
          ),
        ];

      final orchestrator = AssistantOrchestrator(
        adaptiveRouter: AdaptiveRouter(classifier: clf),
        apiService: ApiService(customBaseUrl: 'http://localhost:8000', client: offlineClient),
        objectDetector: detector,
        onDeviceOcrService: FakeOcrService(),
        ttsService: FakeTtsService(),
      );

      final res = await orchestrator.handleQuery(
        query: 'What is in front of me?',
        imageBytes: _makeSolidJpeg(120, 120, 120),
      );

      expect(res.success, isTrue);
      expect(res.usedOfflineFallback, isTrue);
      expect(res.responseText, contains('chair'));
    });

    test('Online backend auto-saved expiry syncs to local SQLite and schedules notification', () async {
      final onlineClient = MockClient((req) async {
        return http.Response(
          json.encode({
            'success': true,
            'intent': 'MEDICINE_READING',
            'response': 'Detected medicine packaging (Paracetamol 500mg). Expiry date: 2027-06-30.',
            'data': {
              'objects': [],
              'auto_saved_expiry': {
                'item': 'Paracetamol 500mg',
                'category': 'medicine',
                'expiry_date': '2027-06-30',
              },
            },
            'error': null,
          }),
          200,
        );
      });

      final clf = StubIntentClassifier(
        const IntentResult(
          intent: IntentCategory.medicineReading,
          rawIntentLabel: 'MEDICINE_READING',
          probability: 0.95,
          confidenceLevel: 'HIGH',
        ),
      );
      final notif = NotificationService();

      final orchestrator = AssistantOrchestrator(
        adaptiveRouter: AdaptiveRouter(classifier: clf),
        apiService: ApiService(customBaseUrl: 'http://localhost:8000', client: onlineClient),
        objectDetector: FakeObjectDetector(),
        onDeviceOcrService: FakeOcrService(),
        notificationService: notif,
        ttsService: FakeTtsService(),
      );

      final res = await orchestrator.handleQuery(
        query: 'Read this medicine label',
        imageBytes: _makeSolidJpeg(255, 255, 255),
      );

      expect(res.success, isTrue);
      expect(res.usedOfflineFallback, isFalse);
      final stored = await ExpiryIntelligenceEngine.listAllExpiryItems();
      expect(stored.any((e) => e.item == 'Paracetamol 500mg'), isTrue);
      expect(notif.scheduledLog.length, equals(3));
    });

    test('Verbal expiry input ("December 5th" / "next Monday") saves clear statement and handles generic confirmation', () async {
      final offlineClient = MockClient((_) async => throw http.ClientException('offline'));
      final clf = StubIntentClassifier(
        const IntentResult(
          intent: IntentCategory.expiryQuery,
          rawIntentLabel: 'EXPIRY_QUERY',
          probability: 0.90,
          confidenceLevel: 'HIGH',
        ),
      );
      final notif = NotificationService();
      final orchestrator = AssistantOrchestrator(
        adaptiveRouter: AdaptiveRouter(classifier: clf),
        apiService: ApiService(customBaseUrl: 'http://localhost:8000', client: offlineClient),
        objectDetector: FakeObjectDetector(),
        onDeviceOcrService: FakeOcrService(),
        notificationService: notif,
        ttsService: FakeTtsService(),
      );

      // Clear item + date ("My paracetamol expires on 20 January 2027") saves immediately without extra friction
      final direct = await orchestrator.handleQuery(query: 'My paracetamol expires on 20 January 2027');
      expect(direct.success, isTrue);
      expect(direct.responseText.toLowerCase(), contains('registered paracetamol'));
      final items = await ExpiryIntelligenceEngine.listAllExpiryItems();
      expect(items.any((e) => e.item == 'paracetamol' && e.expiryDate == '2027-01-20'), isTrue);
      expect(notif.scheduledLog.isNotEmpty, isTrue);

      // Generic item name ("This medicine expires on 15 December 2026") asks for medicine name or confirmation
      final gen = await orchestrator.handleQuery(query: 'This medicine expires on 15 December 2026');
      expect(gen.awaitingConfirmation, isTrue);
      final named = await orchestrator.handleQuery(query: 'Ibuprofen');
      expect(named.success, isTrue);
      expect(named.responseText, contains('Ibuprofen'));

      // Next Monday relative date & 4 status categories
      expect(ExpiryIntelligenceEngine.parseExpiryDate('next Monday', today: DateTime(2026, 11, 27)), equals(DateTime(2026, 11, 30)));
      expect(ExpiryIntelligenceEngine.computeStatus(DateTime(2026, 11, 20), today: DateTime(2026, 11, 29)).status, equals('expired'));
      expect(ExpiryIntelligenceEngine.computeStatus(DateTime(2026, 12, 3), today: DateTime(2026, 11, 29)).status, equals('expiring_7_days'));
      expect(ExpiryIntelligenceEngine.computeStatus(DateTime(2026, 12, 18), today: DateTime(2026, 11, 29)).status, equals('expiring_30_days'));
      expect(ExpiryIntelligenceEngine.computeStatus(DateTime(2027, 3, 1), today: DateTime(2026, 11, 29)).status, equals('valid'));
    });

    test('OCR medicine reading asks confirmation, and EXPIRY_QUERY registers OCR medicine & warns when expired', () async {
      final offlineClient = MockClient((_) async => throw http.ClientException('offline'));
      final clf = StubIntentClassifier(
        const IntentResult(
          intent: IntentCategory.medicineReading,
          rawIntentLabel: 'MEDICINE_READING',
          probability: 0.92,
          confidenceLevel: 'HIGH',
        ),
      );
      final fakeOcr = FakeOcrService()..nextText = 'Amoxicillin 250mg\nEXP 2025-01-10';
      final orchestrator = AssistantOrchestrator(
        adaptiveRouter: AdaptiveRouter(classifier: clf),
        apiService: ApiService(customBaseUrl: 'http://localhost:8000', client: offlineClient),
        objectDetector: FakeObjectDetector(),
        onDeviceOcrService: fakeOcr,
        ttsService: FakeTtsService(),
      );

      final scan = await orchestrator.handleQuery(
        query: 'Read this medicine label',
        imageBytes: _makeSolidJpeg(240, 240, 240),
      );
      expect(scan.awaitingConfirmation, isTrue);
      expect(scan.responseText, contains('2025-01-10'));
      expect(await ExpiryIntelligenceEngine.listAllExpiryItems(), isEmpty);

      final confirm = await orchestrator.handleQuery(query: 'Yes');
      expect(confirm.responseText, contains('Registered Amoxicillin 250mg'));

      clf.nextResult = const IntentResult(
        intent: IntentCategory.expiryQuery,
        rawIntentLabel: 'EXPIRY_QUERY',
        probability: 0.90,
        confidenceLevel: 'HIGH',
      );
      final check = await orchestrator.handleQuery(query: 'Is Amoxicillin expired?');
      expect(check.responseText.toLowerCase(), contains('warning'));
      expect(check.responseText.toLowerCase(), contains('expired'));
    });

    test('Remember Me clarifies unclear frame, handles "I moved my keys to bedroom", and persists across restart', () async {
      final offlineClient = MockClient((_) async => throw http.ClientException('offline'));
      final clf = StubIntentClassifier(
        const IntentResult(
          intent: IntentCategory.memoryStore,
          rawIntentLabel: 'MEMORY_STORE',
          probability: 0.90,
          confidenceLevel: 'HIGH',
        ),
      );
      final detector = FakeObjectDetector();
      final orchestrator = AssistantOrchestrator(
        adaptiveRouter: AdaptiveRouter(classifier: clf),
        apiService: ApiService(customBaseUrl: 'http://localhost:8000', client: offlineClient),
        objectDetector: detector,
        onDeviceOcrService: FakeOcrService(),
        ttsService: FakeTtsService(),
      );

      // 1. Empty transcript handled gracefully without running scene description
      final emptyRes = await orchestrator.handleQuery(query: '   ');
      expect(emptyRes.success, isFalse);
      expect(emptyRes.intent, equals('UNKNOWN'));
      expect(emptyRes.responseText, contains('did not hear'));

      // 2. Unclear frame on "Remember where I kept my wallet" -> asks clarification
      final ask = await orchestrator.handleQuery(
        query: 'Remember where I kept my wallet',
        imageBytes: _makeSolidJpeg(100, 100, 100),
      );
      expect(ask.clarificationRequested, isTrue);
      expect(await VisualMemoryEngine.listAllMemories(), isEmpty);

      // 3. Follow-up voice answer saves wallet on study table
      final reply = await orchestrator.handleQuery(query: 'On the study table');
      expect(reply.success, isTrue);
      expect(reply.responseText, contains('wallet'));
      expect(reply.responseText, contains('study table'));

      // 4. Move wallet using natural language: "I moved my wallet to the bedroom"
      await orchestrator.handleQuery(query: 'I moved my wallet to the bedroom');

      // 5. Simulate reopening app with a brand new orchestrator instance reading same SQLite DB
      final reopened = AssistantOrchestrator(
        adaptiveRouter: AdaptiveRouter(
          classifier: StubIntentClassifier(
            const IntentResult(
              intent: IntentCategory.memoryRetrieve,
              rawIntentLabel: 'MEMORY_RETRIEVE',
              probability: 0.92,
              confidenceLevel: 'HIGH',
            ),
          ),
        ),
        apiService: ApiService(customBaseUrl: 'http://localhost:8000', client: offlineClient),
        objectDetector: detector,
        onDeviceOcrService: FakeOcrService(),
        ttsService: FakeTtsService(),
      );
      final recall = await reopened.handleQuery(query: 'Where did I keep my wallet previously?');
      expect(recall.responseText, contains('bedroom'));
      expect(recall.responseText, contains('study table'));

      // 6. Unregistered item returns explicit not-recorded message
      final missing = await reopened.handleQuery(query: 'Where are my keys?');
      expect(missing.responseText.toLowerCase(), contains('not recorded'));
    });

    test('Real OnDeviceIntentClassifier routes all reported voice commands without falling back to scene description', () async {
      final realRouter = AdaptiveRouter();
      await realRouter.initialize();

      final cases = <String, IntentCategory>{
        'Where are my keys?': IntentCategory.memoryRetrieve,
        'Can you tell me where my wallet is?': IntentCategory.memoryRetrieve,
        'Do you remember where I placed my glasses?': IntentCategory.memoryRetrieve,
        'I kept my phone in the bedroom.': IntentCategory.memoryStore,
        'I moved my keys to the kitchen.': IntentCategory.memoryStore,
        'Forget my keys': IntentCategory.memoryStore,
        'What is this medicine?': IntentCategory.medicineReading,
        'When does my medicine expire?': IntentCategory.expiryQuery,
        'When does my Paracetamol expire?': IntentCategory.expiryQuery,
        'My Paracetamol expires on 15 December 2026.': IntentCategory.expiryQuery,
        'Track my Paracetamol expiry.': IntentCategory.expiryQuery,
        'My medicine expires next month.': IntentCategory.expiryQuery,
        'Read the text in front of me.': IntentCategory.documentReading,
        'Remember that I kept my wallet on the table.': IntentCategory.memoryStore,
        'What items did I ask you to remember?': IntentCategory.memoryRetrieve,
        'Describe the surroundings.': IntentCategory.sceneDescription,
        'Describe the scene': IntentCategory.sceneDescription,
        'This medicine expires on 15 December 2026.': IntentCategory.expiryQuery,
        'Which medicines are expiring soon?': IntentCategory.expiryQuery,
      };

      for (final entry in cases.entries) {
        final decision = await realRouter.routeQuery(entry.key);
        expect(decision.intentResult.intent, equals(entry.value), reason: 'Failed for: ${entry.key}');
        expect(decision.requiresClarification, isFalse, reason: 'Unexpected LOW confidence for: ${entry.key}');
      }
    });

    test('Bidirectional syncWithBackend pushes offline memories/expiries and pulls newer backend updates', () async {
      // Seed local SQLite with offline items
      await VisualMemoryEngine.storeObjectMemory(
        objectName: 'wallet',
        userDefinedName: 'wallet',
        locationContext: 'desk',
        embedding: const [0.1, 0.2],
      );
      await ExpiryIntelligenceEngine.storeExpiryRecord(
        item: 'Paracetamol',
        category: 'medicine',
        expiryDate: '2026-12-15',
        source: 'Offline Voice',
      );

      final pushedMemories = <Map<String, dynamic>>[];
      final pushedExpiries = <Map<String, dynamic>>[];
      final mockClient = MockClient((req) async {
        if (req.url.path == '/api/v1/memory/list') {
          return http.Response(
            json.encode({
              'success': true,
              'items': [
                {
                  'object_name': 'keys',
                  'user_defined_name': 'keys',
                  'location_context': 'bedroom',
                  'description': 'keys at bedroom',
                  'confidence': 0.9,
                  'embedding': [0.2, 0.3],
                  'timestamp': DateTime.now().add(const Duration(seconds: 5)).toIso8601String(),
                }
              ],
            }),
            200,
          );
        }
        if (req.url.path == '/api/v1/expiry/list') {
          return http.Response(json.encode({'success': true, 'items': []}), 200);
        }
        if (req.url.path == '/api/v1/memory/store') {
          pushedMemories.add(json.decode(req.body) as Map<String, dynamic>);
          return http.Response(json.encode({'success': true}), 200);
        }
        if (req.url.path == '/api/v1/expiry/store') {
          pushedExpiries.add(json.decode(req.body) as Map<String, dynamic>);
          return http.Response(json.encode({'success': true}), 200);
        }
        return http.Response('not found', 404);
      });

      final orchestrator = AssistantOrchestrator(
        apiService: ApiService(customBaseUrl: 'http://localhost:8000', client: mockClient),
        objectDetector: FakeObjectDetector(),
        onDeviceOcrService: FakeOcrService(),
        ttsService: FakeTtsService(),
      );
      await orchestrator.syncWithBackend();

      final mems = await VisualMemoryEngine.listAllMemories();
      expect(mems.any((m) => m.userDefinedName == 'keys' && m.locationContext == 'bedroom'), isTrue);
      expect(pushedMemories.any((m) => m['user_defined_name'] == 'wallet'), isTrue);
      expect(pushedExpiries.any((e) => e['item'] == 'Paracetamol'), isTrue);

      // Verify next month parser & Track my Paracetamol expiry extraction
      expect(
        ExpiryIntelligenceEngine.parseExpiryDate('next month', today: DateTime(2026, 11, 29)),
        equals(DateTime(2026, 12, 29)),
      );
      final track = ExpiryIntelligenceEngine.extractExpiryStatement('Track my Paracetamol expiry');
      expect(track, isNotNull);
      expect(track!.item, equals('Paracetamol'));
      expect(track.needsClarification, isTrue);
    });
  });
}
