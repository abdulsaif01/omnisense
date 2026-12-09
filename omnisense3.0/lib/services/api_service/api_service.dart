import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import '../../core/constants/app_constants.dart';


enum ApiFailureType {
  none,
  socketError,
  timeout,
  networkOrCors,
  notFound,
  serverError,
  visionFailed,
  noObjectsDetected,
}

class BackendQueryResponse {
  final bool success;
  final String intent;
  final String responseText;
  final Map<String, dynamic> data;
  final String? error;
  final ApiFailureType failureType;
  final String diagnosticMessage;

  BackendQueryResponse({
    required this.success,
    required this.intent,
    required this.responseText,
    required this.data,
    this.error,
    this.failureType = ApiFailureType.none,
    this.diagnosticMessage = '',
  });

  factory BackendQueryResponse.fromJson(Map<String, dynamic> json) {
    final bool isSuccess = json['success'] as bool? ?? false;
    return BackendQueryResponse(
      success: isSuccess,
      intent: json['intent'] as String? ?? 'UNKNOWN',
      responseText: json['response'] as String? ?? 'No response received from backend.',
      data: json['data'] as Map<String, dynamic>? ?? {},
      error: json['error'] as String?,
      failureType: isSuccess ? ApiFailureType.none : ApiFailureType.visionFailed,
      diagnosticMessage: (json['error'] as String?) ?? (json['response'] as String?) ?? '',
    );
  }

  factory BackendQueryResponse.failure({
    required ApiFailureType failureType,
    required String diagnosticMessage,
    String? rawError,
  }) {
    return BackendQueryResponse(
      success: false,
      intent: 'UNKNOWN',
      responseText: diagnosticMessage,
      data: {},
      error: rawError ?? diagnosticMessage,
      failureType: failureType,
      diagnosticMessage: diagnosticMessage,
    );
  }
}

class ApiService {
  final List<String> _candidateUrls;
  final http.Client _client;
  String _activeBaseUrl = AppConstants.defaultApiBaseUrl;
  bool _knownOffline = false;

  static List<String> get defaultCandidates {
    if (kIsWeb) {
      return ['http://localhost:8000', 'http://127.0.0.1:8000'];
    }
    return [
      'http://127.0.0.1:8000',         // Localhost (Windows / Mac / Linux desktop)
      'http://localhost:8000',         // Localhost alias
      AppConstants.defaultApiBaseUrl,  // PC LAN Wi-Fi IP: http://192.168.131.25:8000
      'http://10.0.2.2:8000',          // Android Emulator loopback
    ];
  }

  ApiService({
    String? customBaseUrl,
    http.Client? client,
  })  : _candidateUrls = customBaseUrl != null
            ? [customBaseUrl, ...defaultCandidates]
            : List<String>.from(defaultCandidates),
        _client = client ?? http.Client() {
    _activeBaseUrl = customBaseUrl ?? AppConstants.defaultApiBaseUrl;
    debugPrint('[OMNISENSE API] Initialized API_BASE_URL = $_activeBaseUrl');
  }


  void setCustomBaseUrl(String ipOrUrl) {
    String formatted = ipOrUrl.trim();
    if (!formatted.startsWith('http://') && !formatted.startsWith('https://')) {
      formatted = 'http://$formatted';
    }
    if (!formatted.contains(':8000') &&
        !formatted.split('://')[1].contains(':')) {
      formatted = '$formatted:8000';
    }
    if (!_candidateUrls.contains(formatted)) {
      _candidateUrls.insert(0, formatted);
    } else {
      _candidateUrls.remove(formatted);
      _candidateUrls.insert(0, formatted);
    }
    _activeBaseUrl = formatted;
    _knownOffline = false;
    debugPrint('[API] Central API_BASE_URL updated to: $_activeBaseUrl');
  }

  String get baseUrl => _activeBaseUrl;
  String get apiBaseUrl => _activeBaseUrl;

  /// Health check backend connectivity to lock onto active URL before heavy queries
  Future<bool> checkHealth() async {
    return (await checkBackendConnection()).isSuccess;
  }

  /// Explicit connection verification for step 9 diagnostic logging
  Future<({bool isSuccess, String activeUrl, String diagnostic})> checkBackendConnection() async {
    final List<String> orderedCandidates = [_activeBaseUrl];
    for (final c in _candidateUrls) {
      if (!orderedCandidates.contains(c)) {
        orderedCandidates.add(c);
      }
    }
    for (final altPortUrl in const ['http://10.0.2.2:8001', 'http://127.0.0.1:8001']) {
      if (!orderedCandidates.contains(altPortUrl)) {
        orderedCandidates.add(altPortUrl);
      }
    }

    String lastErr = 'Connection refused';

    for (final candidate in orderedCandidates) {
      final Uri healthUri = Uri.parse('$candidate/health');
      debugPrint('[OMNISENSE API] [HEALTH] GET $healthUri');
      try {
        final response = await _client
            .get(healthUri)
            .timeout(const Duration(seconds: 3));
        debugPrint('[OMNISENSE API] [HEALTH] HTTP STATUS = ${response.statusCode}');
        if (response.statusCode == 200) {
          _activeBaseUrl = candidate;
          _knownOffline = false;
          debugPrint('[BACKEND CHECK]\nBackend URL: $candidate\nHealth: $healthUri\nStatus: Connected');
          return (isSuccess: true, activeUrl: candidate, diagnostic: 'Backend: Connected');
        } else {
          lastErr = 'HTTP ${response.statusCode}';
          debugPrint('[BACKEND CHECK]\nBackend URL: $candidate\nHealth: $healthUri\nStatus: HTTP ${response.statusCode}');
        }
      } catch (e) {
        lastErr = e.toString();
        debugPrint('[BACKEND CHECK]\nBackend URL: $candidate\nHealth: $healthUri\nERROR: $e');
      }
    }

    _knownOffline = true;
    return (
      isSuccess: false,
      activeUrl: _activeBaseUrl,
      diagnostic: 'Backend URL: $_activeBaseUrl\nHealth: $_activeBaseUrl/health\nStatus: Disconnected ($lastErr)'
    );
  }


  /// Send query and base64 image frame to FastAPI backend server
  Future<BackendQueryResponse> processQuery({
    required String query,
    String? imageB64,
    String? intentHint,
    String? confidence,
    List<double>? queryEmbedding,
    bool confirmSave = false,
  }) async {
    final Map<String, dynamic> payload = {
      'query': query,
      'image_b64': imageB64,
      'user_id': 'flutter_user_1',
      'intent_hint': ?intentHint,
      'confidence': ?confidence,
      'confirm_save': confirmSave,
      if (queryEmbedding != null && queryEmbedding.isNotEmpty) 'query_embedding': queryEmbedding,
    };

    final List<String> orderedCandidates = [_activeBaseUrl];
    if (!_knownOffline) {
      for (final c in _candidateUrls) {
        if (!orderedCandidates.contains(c)) {
          orderedCandidates.add(c);
        }
      }
    }

    ApiFailureType lastFailureType = ApiFailureType.socketError;
    String lastErrorMessage = 'Cannot connect to OmniSense backend.';

    for (int i = 0; i < orderedCandidates.length; i++) {
      final candidate = orderedCandidates[i];
      final Uri endpoint = Uri.parse('$candidate/api/v1/query');
      debugPrint('[API] Requesting: $endpoint (Attempt ${i + 1}/${orderedCandidates.length})');

      try {
        final timeoutDuration = _knownOffline
            ? const Duration(seconds: 2)
            : ((candidate == _activeBaseUrl) ? const Duration(seconds: 12) : const Duration(seconds: 3));
        final response = await _client
            .post(
              endpoint,
              headers: {
                'Content-Type': 'application/json',
                'bypass-tunnel-reminder': 'true',
              },
              body: json.encode(payload),
            )
            .timeout(timeoutDuration);

        debugPrint('[API] Status: ${response.statusCode} from $candidate');

        if (response.statusCode == 200) {
          _activeBaseUrl = candidate;
          _knownOffline = false;
          final Map<String, dynamic> jsonMap = json.decode(response.body);
          final res = BackendQueryResponse.fromJson(jsonMap);
          if (!res.success) {
            return BackendQueryResponse.failure(
              failureType: ApiFailureType.visionFailed,
              diagnosticMessage: res.responseText.isNotEmpty
                  ? res.responseText
                  : 'Unable to analyze the current image. Please try again.',
              rawError: res.error,
            );
          }
          return res;
        } else if (response.statusCode == 404) {
          lastFailureType = ApiFailureType.notFound;
          lastErrorMessage = 'OmniSense API endpoint not found (HTTP 404).';
        } else if (response.statusCode >= 500) {
          lastFailureType = ApiFailureType.serverError;
          lastErrorMessage = 'OmniSense backend returned an error (HTTP ${response.statusCode}).';
        } else {
          lastFailureType = ApiFailureType.networkOrCors;
          lastErrorMessage = 'Backend returned unexpected HTTP status: ${response.statusCode}.';
        }
      } on SocketException catch (e) {
        debugPrint('[API WARNING] SocketException for $candidate: $e');
        lastFailureType = ApiFailureType.socketError;
        lastErrorMessage = 'Cannot connect to OmniSense backend at $_activeBaseUrl.';
      } on TimeoutException catch (e) {
        debugPrint('[API WARNING] TimeoutException for $candidate: $e');
        lastFailureType = ApiFailureType.timeout;
        lastErrorMessage = 'Connection to OmniSense backend timed out at $_activeBaseUrl.';
      } catch (e) {
        debugPrint('[API WARNING] Connection exception for $candidate: $e');
        lastFailureType = ApiFailureType.networkOrCors;
        lastErrorMessage = 'Network or CORS policy error communicating with backend ($_activeBaseUrl).';
      }
    }


    _knownOffline = true;
    debugPrint('[API ERROR] All candidate URLs failed. Final diagnostic: $lastErrorMessage');
    return BackendQueryResponse.failure(
      failureType: lastFailureType,
      diagnosticMessage: lastErrorMessage,
    );
  }

  /// Directly persist a confirmed expiry record to the backend database.
  Future<bool> storeExpiry({
    required String item,
    required String category,
    required String expiryDate,
    String source = 'Voice Confirmed',
  }) async {
    try {
      final res = await _client
          .post(
            Uri.parse('$_activeBaseUrl/api/v1/expiry/store'),
            headers: {'Content-Type': 'application/json', 'bypass-tunnel-reminder': 'true'},
            body: json.encode({
              'item': item,
              'category': category,
              'expiry_date': expiryDate,
              'source': source,
              'user_id': 'flutter_user_1',
            }),
          )
          .timeout(const Duration(seconds: 5));
      if (res.statusCode == 200) {
        final decoded = json.decode(res.body) as Map<String, dynamic>;
        return decoded['success'] == true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Directly persist a visual memory record to the backend database.
  Future<bool> storeMemory({
    required String objectName,
    required String userDefinedName,
    required String locationContext,
    String description = '',
    double confidence = 0.90,
    List<double> embedding = const [],
  }) async {
    try {
      final res = await _client
          .post(
            Uri.parse('$_activeBaseUrl/api/v1/memory/store'),
            headers: {'Content-Type': 'application/json', 'bypass-tunnel-reminder': 'true'},
            body: json.encode({
              'object_name': objectName,
              'user_defined_name': userDefinedName,
              'location_context': locationContext,
              'description': description,
              'confidence': confidence,
              'embedding': embedding,
              'user_id': 'flutter_user_1',
            }),
          )
          .timeout(const Duration(seconds: 5));
      if (res.statusCode == 200) {
        final decoded = json.decode(res.body) as Map<String, dynamic>;
        return decoded['success'] == true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Fetch persistent visual memories from backend for local SQLite synchronization.
  Future<List<Map<String, dynamic>>> fetchRemoteMemories() async {
    try {
      final res = await _client
          .get(
            Uri.parse('$_activeBaseUrl/api/v1/memory/list?user_id=flutter_user_1'),
            headers: {'bypass-tunnel-reminder': 'true'},
          )
          .timeout(const Duration(seconds: 4));
      if (res.statusCode == 200) {
        final decoded = json.decode(res.body) as Map<String, dynamic>;
        final items = decoded['items'];
        if (items is List) {
          return items.map((e) => Map<String, dynamic>.from(e as Map)).toList();
        }
      }
    } catch (_) {}
    return const [];
  }

  /// Cancel any active multi-step task session on the backend.
  Future<bool> cancelTask() async {
    try {
      final res = await _client
          .post(
            Uri.parse('$_activeBaseUrl/api/v1/task/cancel'),
            headers: {'Content-Type': 'application/json', 'bypass-tunnel-reminder': 'true'},
            body: json.encode({'user_id': 'flutter_user_1'}),
          )
          .timeout(const Duration(seconds: 3));
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  /// Fetch persistent expiry records from backend for local SQLite synchronization.
  Future<List<Map<String, dynamic>>> fetchRemoteExpiryItems() async {
    try {
      final res = await _client
          .get(
            Uri.parse('$_activeBaseUrl/api/v1/expiry/list?user_id=flutter_user_1'),
            headers: {'bypass-tunnel-reminder': 'true'},
          )
          .timeout(const Duration(seconds: 4));
      if (res.statusCode == 200) {
        final decoded = json.decode(res.body) as Map<String, dynamic>;
        final items = decoded['items'];
        if (items is List) {
          return items.map((e) => Map<String, dynamic>.from(e as Map)).toList();
        }
      }
    } catch (_) {}
    return const [];
  }
}
