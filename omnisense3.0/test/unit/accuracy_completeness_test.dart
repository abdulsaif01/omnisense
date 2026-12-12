import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:image/image.dart' as img;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:omnisense/core/constants/app_constants.dart';
import 'package:omnisense/core/utilities/image_quality.dart';
import 'package:omnisense/data/database/local_database_helper.dart';
import 'package:omnisense/features/expiry/expiry_intelligence_engine.dart';
import 'package:omnisense/features/intent/adaptive_router.dart';
import 'package:omnisense/features/memory/visual_memory_engine.dart';
import 'package:omnisense/features/ocr/ocr_document_engine.dart';
import 'package:omnisense/features/tasks/task_state_machine.dart';
import 'package:omnisense/features/vision/change_detection_engine.dart';
import 'package:omnisense/features/vision/spatial_reasoning_engine.dart';
import 'package:omnisense/ml/document_classifier/document_classifier_interface.dart';
import 'package:omnisense/ml/embeddings/mobile_embedding_service.dart';
import 'package:omnisense/ml/intent_classifier/on_device_intent_classifier.dart';
import 'package:omnisense/ml/object_detector/object_detector_interface.dart';
import 'package:omnisense/services/notification_service/notification_service.dart';
import 'package:omnisense/services/update_service/app_update_service.dart';

Uint8List _encodeTestJpeg(int r, int g, int b, {int w = 64, int h = 64}) {
  final image = img.Image(width: w, height: h);
  img.fill(image, color: img.ColorRgb8(r, g, b));
  return Uint8List.fromList(img.encodeJpg(image));
}

Uint8List _encodeSplitJpeg() {
  final image = img.Image(width: 64, height: 64);
  for (int y = 0; y < 64; y++) {
    for (int x = 0; x < 64; x++) {
      if (x < 32) {
        image.setPixelRgba(x, y, 220, 40, 40, 255);
      } else {
        image.setPixelRgba(x, y, 40, 80, 220, 255);
      }
    }
  }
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
        version: 3,
        onCreate: (db, version) async => LocalDatabaseHelper.createTables(db),
      ),
    );
    LocalDatabaseHelper.setTestDatabase(db);
  });

  tearDown(() async {
    await LocalDatabaseHelper.closeForTests();
  });

  group('Intent Disambiguation & Edge Cases', () {
    test('Does not hijack how-to general, baseline save, privacy, or task commands', () async {
      final router = AdaptiveRouter();
      await router.initialize();

      expect((await router.routeQuery('How do I remember an object?')).intentResult.intent, IntentCategory.generalQuery);
      expect((await router.routeQuery('How do I check expiry dates?')).intentResult.intent, IntentCategory.generalQuery);
      expect((await router.routeQuery('Save this as my scene baseline')).intentResult.intent, IntentCategory.changeDetection);
      expect((await router.routeQuery('Delete stored medicine records')).intentResult.intent, IntentCategory.privacyRequest);
      expect((await router.routeQuery('Start task to verify my prescription bottle')).intentResult.intent, IntentCategory.taskAssistance);
      expect((await router.routeQuery('Find my work keys in memory')).intentResult.intent, IntentCategory.memoryRetrieve);
      expect((await router.routeQuery('Start my morning routine')).intentResult.intent, IntentCategory.routineQuery);

      // Everyday short questions must route with >= MEDIUM confidence (no LOW clarification stall)
      for (final q in const [
        ('What is this?', IntentCategory.sceneDescription),
        ('What can you see?', IntentCategory.sceneDescription),
        ('What is on the chair?', IntentCategory.sceneDescription),
        ('What object is this?', IntentCategory.objectIdentification),
        ('What does it say?', IntentCategory.documentReading),
        ('Is anything blocking me?', IntentCategory.hazardQuery),
        ('Help', IntentCategory.generalQuery),
      ]) {
        final d = await router.routeQuery(q.$1);
        expect(d.intentResult.intent, equals(q.$2), reason: 'Query: ${q.$1}');
        expect(d.requiresClarification, isFalse, reason: 'Unexpected LOW for: ${q.$1}');
      }
    });
  });

  group('Spatial Reasoning: Synonyms, Counting, Proximity & Hazards', () {
    test('Matches synonyms, counts objects, and prioritizes closer hazards', () {
      const detections = [
        Detection(
          label: 'cell phone',
          confidence: 0.92,
          boundingBox: BoundingBox(left: 0.4, top: 0.4, right: 0.6, bottom: 0.6),
        ),
        Detection(
          label: 'chair',
          confidence: 0.90,
          boundingBox: BoundingBox(left: 0.05, top: 0.3, right: 0.28, bottom: 0.85),
        ),
        Detection(
          label: 'chair',
          confidence: 0.88,
          boundingBox: BoundingBox(left: 0.72, top: 0.1, right: 0.95, bottom: 0.7),
        ),
        Detection(
          label: 'cup',
          confidence: 0.86,
          boundingBox: BoundingBox(left: 0.35, top: 0.4, right: 0.45, bottom: 0.55),
        ),
      ];

      final phoneAns = SpatialReasoningEngine.answerObjectQuery('Where is my smartphone?', detections);
      expect(phoneAns, contains('cell phone'));
      expect(phoneAns, contains('directly in front of you'));

      final mugAns = SpatialReasoningEngine.answerObjectQuery('Can you find my coffee mug?', detections);
      expect(mugAns, contains('cup'));

      final countAns = SpatialReasoningEngine.answerObjectQuery('How many chairs are in front of me?', detections);
      expect(countAns, contains('I count 2 chairs'));

      final hazardAns = SpatialReasoningEngine.describeHazards(detections, {'chair', 'cup'});
      expect(hazardAns, contains('chair'));
      expect(hazardAns.indexOf('chair'), lessThan(hazardAns.indexOf('cup')));
    });
  });

  group('OCR Document Intelligence Accuracy', () {
    final ocr = OCRDocumentEngine();

    test('Does not misclassify Express Mart receipt as medicine and speaks bottom total', () async {
      const receipt = 'Express Supermarket\n1x Milk \$3.50\n1x Bread \$2.50\nTax: \$0.60\nGrand Total: \$6.60';
      final cls = await ocr.classifyDocument(receipt);
      expect(cls.category, equals(DocumentCategory.billReceipt));

      final doc = ocr.processDocument(receipt);
      expect(doc.category, equals(DocumentCategory.billReceipt));
      expect(doc.extractedFields['Total Amount'], equals('\$6.60'));
      expect(doc.summarySpeech, contains('\$6.60'));
    });

    test('Skips boilerplate Rx header when picking medicine title and detects dot dates', () {
      const medText = 'Rx #994821\nAmoxicillin 500mg Capsules\nTake 1 capsule every 8 hours\nEXP: 15.12.2026';
      final doc = ocr.processDocument(medText);
      expect(doc.category, equals(DocumentCategory.medicine));
      expect(doc.detectedItemName, equals('Amoxicillin 500mg Capsules'));
      expect(doc.extractedExpiryDate, equals('2026-12-15'));
      expect(doc.summarySpeech, contains('Amoxicillin 500mg Capsules'));
    });
  });

  group('Visual Memory Ranking & Crop Embeddings', () {
    test('Distinct named items do not overwrite and ranking prefers exact multi-token match', () async {
      await VisualMemoryEngine.storeObjectMemory(
        objectName: 'keys',
        userDefinedName: 'office keys',
        locationContext: 'top desk drawer',
        embedding: const [],
      );
      await VisualMemoryEngine.storeObjectMemory(
        objectName: 'keys',
        userDefinedName: 'house keys',
        locationContext: 'hallway hook',
        embedding: const [],
      );

      final all = await VisualMemoryEngine.listAllMemories();
      expect(all.length, equals(2));

      final officeAns = await VisualMemoryEngine.retrieveObjectLocation('Where did I keep my office keys?');
      expect(officeAns, contains('office keys'));
      expect(officeAns, contains('top desk drawer'));

      final embSvc = MobileEmbeddingService();
      final splitImg = _encodeSplitJpeg();
      final leftEmb = await embSvc.generateCropEmbedding(
        splitImg,
        const BoundingBox(left: 0.0, top: 0.0, right: 0.45, bottom: 1.0),
      );
      final rightEmb = await embSvc.generateCropEmbedding(
        splitImg,
        const BoundingBox(left: 0.55, top: 0.0, right: 1.0, bottom: 1.0),
      );
      expect(leftEmb.length, equals(64));
      expect(embSvc.calculateCosineSimilarity(leftEmb, rightEmb), lessThan(0.85));
    });

    test('Strips "that my" prefix and matches synonyms like spectacles -> glasses', () async {
      final res = await VisualMemoryEngine.storeFromQueryStructured('Remember that my glasses are on the nightstand');
      expect(res.saved, isTrue);
      expect(res.record?.userDefinedName, equals('glasses'));

      final recall = await VisualMemoryEngine.retrieveObjectLocation('Where are my spectacles?');
      expect(recall, contains('nightstand'));
    });
  });

  group('Expiry Intelligence, Notifications, Change Detection, Tasks & Quality', () {
    test('Rejects invalid calendar overflow dates, parses new formats, and cancels item notifications', () async {
      expect(ExpiryIntelligenceEngine.parseExpiryDate('2026-02-31'), isNull);
      expect(ExpiryIntelligenceEngine.parseExpiryDate('31/02/2026'), isNull);
      expect(ExpiryIntelligenceEngine.parseExpiryDate('15.12.2026'), equals(DateTime(2026, 12, 15)));
      expect(ExpiryIntelligenceEngine.parseExpiryDate('15-DEC-2026'), equals(DateTime(2026, 12, 15)));
      expect(ExpiryIntelligenceEngine.parseExpiryDate('2027-06'), equals(DateTime(2027, 6, 30)));
      expect(
        ExpiryIntelligenceEngine.parseExpiryDate('end of month', today: DateTime(2026, 11, 10)),
        equals(DateTime(2026, 11, 30)),
      );

      final stmt = ExpiryIntelligenceEngine.extractExpiryStatement('Record that my eye drops expire in December 2027');
      expect(stmt, isNotNull);
      expect(stmt!.item, equals('eye drops'));
      expect(stmt.expiryDate, equals('2027-12-31'));

      final notif = NotificationService();
      await notif.scheduleExpiryReminders(
        itemName: 'Eye Drops',
        rawExpiryDate: '2027-12-31',
        nowOverride: DateTime(2026, 12, 1),
      );
      expect(notif.scheduledLog.length, equals(3));
      await notif.cancelItemReminders('Eye Drops');
      expect(notif.scheduledLog, isEmpty);
    });

    test('ChangeDetectionEngine handles targeted object queries and baseline updates', () async {
      final jpg = _encodeTestJpeg(120, 120, 120);
      final sig = ChangeDetectionEngine.computeGridSignature(jpg);
      await ChangeDetectionEngine.saveBaseline(
        detections: const [
          Detection(
            label: 'cup',
            confidence: 0.9,
            boundingBox: BoundingBox(left: 0.1, top: 0.4, right: 0.25, bottom: 0.6),
          ),
        ],
        gridSignature: sig,
      );

      final movedRes = await ChangeDetectionEngine.compareWithBaseline(
        currentDetections: const [
          Detection(
            label: 'cup',
            confidence: 0.91,
            boundingBox: BoundingBox(left: 0.75, top: 0.4, right: 0.9, bottom: 0.6),
          ),
        ],
        currentGridSignature: sig,
        query: 'Did someone move my coffee mug?',
      );
      expect(movedRes.summary, contains('Yes, your cup moved'));

      final updateRes = await ChangeDetectionEngine.compareWithBaseline(
        currentDetections: const [],
        currentGridSignature: sig,
        query: 'Update scene baseline',
      );
      expect(updateRes.summary, contains('Updated and saved'));
    });

    test('TaskStateMachine matches synonyms and handles "I found it"', () async {
      final tm = TaskStateMachine();
      final s1 = await tm.startOrAdvance(
        query: 'Help me find my phone',
        detections: const [
          Detection(
            label: 'cell phone',
            confidence: 0.9,
            boundingBox: BoundingBox(left: 0.05, top: 0.4, right: 0.2, bottom: 0.6),
          ),
        ],
        rawOcrText: '',
      );
      expect(s1.isComplete, isFalse);
      expect(s1.responseText, contains('cell phone'));

      final s2 = await tm.startOrAdvance(
        query: 'I found it',
        detections: const [],
        rawOcrText: '',
      );
      expect(s2.isComplete, isTrue);
      expect(tm.hasActiveTask, isFalse);
    });

    test('ImageQualityChecker flags washed-out overexposed JPEG frames', () {
      final bright = _encodeTestJpeg(253, 253, 253);
      final q = ImageQualityChecker.evaluateFrame(bytes: bright, width: 64, height: 64);
      expect(q.level, equals(ImageQualityLevel.low));
      expect(q.isUsable, isFalse);
    });

    test('SpatialReasoningEngine answers open object identification & generic count questions', () {
      const detections = [
        Detection(
          label: 'chair',
          confidence: 0.78,
          boundingBox: BoundingBox(left: 0.25, top: 0.30, right: 0.70, bottom: 0.85),
        ),
        Detection(
          label: 'backpack',
          confidence: 0.65,
          boundingBox: BoundingBox(left: 0.40, top: 0.45, right: 0.68, bottom: 0.65),
        ),
      ];

      final idAns = SpatialReasoningEngine.answerObjectQuery('What object is this?', detections);
      expect(idAns, contains('chair'));
      expect(idAns, contains('backpack'));
      expect(idAns, isNot(contains('could not find')));

      final countAllAns = SpatialReasoningEngine.answerObjectQuery('How many objects are there?', detections);
      expect(countAllAns, contains('I count 2 objects'));
    });

    test('OnDeviceIntentClassifier handles everyday visual and capability questions cleanly', () async {
      final classifier = OnDeviceIntentClassifier();
      await classifier.initialize();

      final cases = <String, String>{
        'What is this?': 'SCENE_DESCRIPTION',
        'What can you see?': 'SCENE_DESCRIPTION',
        "Tell me what's in front of me": 'SCENE_DESCRIPTION',
        'What color is this?': 'SCENE_DESCRIPTION',
        'Is the light on?': 'SCENE_DESCRIPTION',
        'What object is this?': 'OBJECT_IDENTIFICATION',
        'Is there a chair?': 'OBJECT_IDENTIFICATION',
        'What can you do?': 'GENERAL_QUERY',
        'Say that again': 'APP_CONTROL',
        'Check for updates': 'APP_CONTROL',
      };

      for (final entry in cases.entries) {
        final res = await classifier.classify(entry.key);
        expect(res.rawIntentLabel, equals(entry.value), reason: 'Query: ${entry.key}');
        expect(res.confidenceLevel, equals('HIGH'), reason: 'Query: ${entry.key}');
      }
    });

    test('ImageQualityChecker describes ambient lighting and dominant center color accurately', () {
      final darkJpg = _encodeTestJpeg(10, 10, 10);
      final darkReport = ImageQualityChecker.describeLightingAndColors(darkJpg);
      expect(darkReport.lightingLevel, contains('dark'));
      expect(darkReport.dominantColor, equals('black'));

      final blueJpg = _encodeTestJpeg(30, 90, 220);
      final blueReport = ImageQualityChecker.describeLightingAndColors(blueJpg);
      expect(blueReport.dominantColor, equals('blue'));
      expect(blueReport.spokenSummary, contains('blue'));
    });

    test('AppUpdateService compares versions, detects GitHub & LAN updates, and validates APK header', () async {
      expect(AppUpdateService.compareVersions('v3.1.0', '3.0.0+3'), greaterThan(0));
      expect(AppUpdateService.compareVersions('3.0.0', 'v3.0.0'), equals(0));
      expect(AppUpdateService.compareVersions('2.9.5', '3.0.0'), lessThan(0));

      final mockGithubClient = MockClient((request) async {
        if (request.url.path.endsWith('/releases/latest')) {
          return http.Response(
            json.encode({
              'tag_name': 'v3.2.0',
              'body': 'Improved detection',
              'html_url': 'https://github.com/abdulsaif01/omnisense/releases/tag/v3.2.0',
              'assets': [
                {
                  'name': 'app-release.apk',
                  'browser_download_url': 'https://example.com/app-release.apk',
                }
              ],
            }),
            200,
          );
        }
        if (request.url.toString() == 'https://example.com/app-release.apk') {
          return http.Response.bytes([0x50, 0x4B, 0x03, 0x04, 0x00, 0x00], 200);
        }
        return http.Response('Not found', 404);
      });

      final tempDir = await Directory.systemTemp.createTemp('omnisense_upd_test_');
      addTearDown(() async {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      });

      const updaterChannel = MethodChannel('com.omnisense.omnisense/updater');
      String? invokedInstallPath;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        updaterChannel,
        (call) async {
          if (call.method == 'getAppVersion') {
            return {'versionName': '3.0.0', 'versionCode': 3};
          }
          if (call.method == 'installApk') {
            invokedInstallPath = (call.arguments as Map)['path'] as String?;
            return 'started';
          }
          return null;
        },
      );
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(updaterChannel, null);
      });

      final updater = AppUpdateService(
        client: mockGithubClient,
        tempDirProvider: () async => tempDir,
      );
      final info = await updater.checkForUpdate();
      expect(info.hasUpdate, isTrue);
      expect(info.latestVersion, equals('3.2.0'));
      expect(info.downloadUrl, equals('https://example.com/app-release.apk'));

      final installRes = await updater.downloadAndInstallUpdate(info);
      expect(installRes.success, isTrue);
      expect(invokedInstallPath, isNotNull);
      expect(await File(invokedInstallPath!).exists(), isTrue);

      // Invalid non-APK response must be rejected cleanly
      final badClient = MockClient((_) async => http.Response('<html>error</html>', 200));
      final badUpdater = AppUpdateService(client: badClient, tempDirProvider: () async => tempDir);
      final badRes = await badUpdater.downloadAndInstallUpdate(info);
      expect(badRes.success, isFalse);
      expect(badRes.message, contains('not a valid Android APK'));
    });
  });
}
