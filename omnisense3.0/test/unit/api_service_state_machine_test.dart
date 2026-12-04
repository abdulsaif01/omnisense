import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:omnisense/data/database/local_database_helper.dart';
import 'package:omnisense/services/api_service/api_service.dart';
import 'package:omnisense/features/voice/accessible_mic_button.dart';
import 'package:omnisense/features/memory/visual_memory_engine.dart';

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
  group('ApiService Unit Tests', () {
    test('Successful backend API response parsing', () async {
      final mockClient = MockClient((request) async {
        final mockResponse = {
          'success': true,
          'intent': 'SCENE_DESCRIPTION',
          'response': 'I can clearly see a bottle to your upper right.',
          'data': {'confidence': 'HIGH'},
          'error': null
        };
        return http.Response(json.encode(mockResponse), 200);
      });

      final apiService = ApiService(customBaseUrl: 'http://localhost:8000', client: mockClient);
      final res = await apiService.processQuery(query: 'What is in front of me?');

      expect(res, isNotNull);
      expect(res.success, isTrue);
      expect(res.intent, equals('SCENE_DESCRIPTION'));
      expect(res.responseText, contains('bottle'));
    });

    test('Backend server offline returns diagnostic failure response', () async {
      final mockClient = MockClient((request) async {
        throw http.ClientException('Connection refused');
      });

      final apiService = ApiService(customBaseUrl: 'http://localhost:8000', client: mockClient);
      final res = await apiService.processQuery(query: 'What is in front of me?');

      expect(res, isNotNull);
      expect(res.success, isFalse);
      expect(res.failureType, equals(ApiFailureType.networkOrCors));
      expect(res.responseText, contains('Network or CORS policy error'));
    });
  });

  group('MicState Enum & VisualMemory Dynamic Extraction Tests', () {
    test('MicState enum contains all required states', () {
      expect(MicState.values, contains(MicState.idle));
      expect(MicState.values, contains(MicState.listening));
      expect(MicState.values, contains(MicState.processing));
      expect(MicState.values, contains(MicState.generatingResponse));
      expect(MicState.values, contains(MicState.speaking));
      expect(MicState.values, contains(MicState.error));
    });

    test('Visual memory extracts item and location dynamically from query', () async {
      final responseText = await VisualMemoryEngine.storeFromUserQuery('Remember that my wallet is on the shelf');
      expect(responseText, contains('wallet'));
      expect(responseText, contains('shelf'));
    });
  });
}
