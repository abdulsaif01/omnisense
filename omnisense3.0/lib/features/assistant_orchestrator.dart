import 'dart:convert';
import 'package:flutter/foundation.dart';
import '../core/constants/app_constants.dart';
import '../core/utilities/image_quality.dart';
import '../ml/embeddings/embedding_service_interface.dart';
import '../ml/embeddings/mobile_embedding_service.dart';
import '../ml/object_detector/mobile_object_detector.dart';
import '../ml/object_detector/object_detector_interface.dart';
import '../services/api_service/api_service.dart';
import '../services/notification_service/notification_service.dart';
import '../services/tts_service/tts_service.dart';
import 'expiry/expiry_intelligence_engine.dart';
import 'intent/adaptive_router.dart';
import 'memory/visual_memory_engine.dart';
import 'ocr/ocr_document_engine.dart';
import 'ocr/on_device_ocr_service.dart';
import 'tasks/task_state_machine.dart';
import 'vision/change_detection_engine.dart';
import 'vision/spatial_reasoning_engine.dart';

enum PendingActionType {
  confirmExpiry,
  clarifyExpiryDate,
  clarifyMemoryItem,
}

class PendingVoiceAction {
  final PendingActionType type;
  final String item;
  final String category;
  final String? expiryDate;
  final String? rawExpiryText;
  final String? source;
  final bool isGenericName;
  final List<Detection> detections;
  final List<double> embedding;

  const PendingVoiceAction({
    required this.type,
    this.item = '',
    this.category = 'general',
    this.expiryDate,
    this.rawExpiryText,
    this.source,
    this.isGenericName = false,
    this.detections = const [],
    this.embedding = const [],
  });
}

class AssistantDispatchResult {
  final bool success;
  final String intent;
  final String confidence;
  final String responseText;
  final bool usedOfflineFallback;
  final bool clarificationRequested;
  final bool awaitingConfirmation;
  final ActiveTaskSession? activeTask;
  final List<Detection> detections;

  const AssistantDispatchResult({
    required this.success,
    required this.intent,
    required this.confidence,
    required this.responseText,
    required this.usedOfflineFallback,
    this.clarificationRequested = false,
    this.awaitingConfirmation = false,
    this.activeTask,
    this.detections = const [],
  });
}

class AssistantOrchestrator {
  final AdaptiveRouter adaptiveRouter;
  final ApiService apiService;
  final ObjectDetectionService objectDetector;
  final OnDeviceOcrService onDeviceOcrService;
  final OCRDocumentEngine ocrDocumentEngine;
  final EmbeddingService embeddingService;
  final TaskStateMachine taskStateMachine;
  final NotificationService notificationService;
  final TextToSpeechService ttsService;

  bool preferOffline = false;
  String _lastSpokenResponse = AppConstants.audioReady;
  PendingVoiceAction? _pendingAction;

  PendingVoiceAction? get pendingAction => _pendingAction;

  static const Set<String> _hazardLabels = {
    'chair', 'couch', 'dining table', 'bed', 'bench', 'backpack',
    'suitcase', 'handbag', 'bottle', 'cup', 'potted plant', 'bicycle',
    'dog', 'cat', 'person', 'umbrella', 'skateboard',
  };

  AssistantOrchestrator({
    AdaptiveRouter? adaptiveRouter,
    ApiService? apiService,
    ObjectDetectionService? objectDetector,
    OnDeviceOcrService? onDeviceOcrService,
    OCRDocumentEngine? ocrDocumentEngine,
    EmbeddingService? embeddingService,
    TaskStateMachine? taskStateMachine,
    NotificationService? notificationService,
    required this.ttsService,
  })  : adaptiveRouter = adaptiveRouter ?? AdaptiveRouter(),
        apiService = apiService ?? ApiService(),
        objectDetector = objectDetector ?? MobileObjectDetector(),
        onDeviceOcrService = onDeviceOcrService ?? OnDeviceOcrService(),
        ocrDocumentEngine = ocrDocumentEngine ?? OCRDocumentEngine(),
        embeddingService = embeddingService ?? MobileEmbeddingService(),
        taskStateMachine = taskStateMachine ?? TaskStateMachine(),
        notificationService = notificationService ?? NotificationService();

  Future<void> initialize() async {
    await adaptiveRouter.initialize();
    await objectDetector.initialize();
    await embeddingService.initialize();
    await notificationService.initialize();
  }

  /// Bidirectional timestamp-aware sync between backend DB and local SQLite.
  Future<void> syncWithBackend() async {
    if (preferOffline) return;
    try {
      final remoteMemories = await apiService.fetchRemoteMemories();
      final localMemories = await VisualMemoryEngine.listAllMemories();
      final Map<String, Map<String, dynamic>> remoteByKey = {
        for (final rm in remoteMemories)
          if ((rm['user_defined_name']?.toString() ?? '').isNotEmpty)
            rm['user_defined_name'].toString().toLowerCase(): rm,
      };
      final Map<String, VisualMemoryItem> localByKey = {
        for (final lm in localMemories) lm.userDefinedName.toLowerCase(): lm,
      };

      // Pull remote-only or strictly newer remote memories -> local SQLite
      for (final entry in remoteByKey.entries) {
        final rm = entry.value;
        final name = rm['user_defined_name']?.toString() ?? '';
        final loc = rm['location_context']?.toString() ?? '';
        if (name.isEmpty || loc.isEmpty) continue;
        final local = localByKey[entry.key];
        final remoteTs = rm['timestamp']?.toString() ?? '';
        final shouldPull = local == null ||
            (local.locationContext.toLowerCase() != loc.toLowerCase() &&
                remoteTs.compareTo(local.timestamp) > 0);
        if (shouldPull) {
          final embRaw = rm['embedding'];
          final embList = embRaw is List
              ? embRaw.map((e) => (e as num).toDouble()).toList()
              : <double>[];
          await VisualMemoryEngine.storeObjectMemory(
            objectName: rm['object_name']?.toString() ?? name,
            userDefinedName: name,
            locationContext: loc,
            description: rm['description']?.toString() ?? '',
            confidence: (rm['confidence'] as num?)?.toDouble() ?? 0.9,
            embedding: embList,
          );
        }
      }

      // Push local-only or strictly newer local memories -> backend
      for (final lm in localMemories) {
        final remote = remoteByKey[lm.userDefinedName.toLowerCase()];
        final remoteTs = remote?['timestamp']?.toString() ?? '';
        final shouldPush = remote == null || lm.timestamp.compareTo(remoteTs) > 0;
        if (shouldPush) {
          await apiService.storeMemory(
            objectName: lm.objectName,
            userDefinedName: lm.userDefinedName,
            locationContext: lm.locationContext,
            description: lm.description,
            confidence: lm.confidence,
            embedding: lm.embedding,
          );
        }
      }

      final remoteExpiries = await apiService.fetchRemoteExpiryItems();
      final localExpiries = await ExpiryIntelligenceEngine.listAllExpiryItems();
      final Map<String, Map<String, dynamic>> remoteExpByKey = {
        for (final reItem in remoteExpiries)
          if ((reItem['item']?.toString() ?? '').isNotEmpty)
            reItem['item'].toString().toLowerCase(): reItem,
      };
      final Map<String, ExpiryRecord> localExpByKey = {
        for (final le in localExpiries) le.item.toLowerCase(): le,
      };

      for (final entry in remoteExpByKey.entries) {
        final reItem = entry.value;
        final item = reItem['item']?.toString() ?? '';
        final expDate = reItem['expiry_date']?.toString() ?? '';
        if (item.isEmpty || expDate.isEmpty) continue;
        final local = localExpByKey[entry.key];
        final remoteTs = reItem['timestamp']?.toString() ?? '';
        if (local == null ||
            (local.expiryDate != expDate && remoteTs.compareTo(local.timestamp) > 0)) {
          await ExpiryIntelligenceEngine.storeExpiryRecord(
            item: item,
            category: reItem['category']?.toString() ?? 'general',
            expiryDate: expDate,
            source: reItem['source']?.toString() ?? 'Backend Sync',
          );
        }
      }

      for (final le in localExpiries) {
        final remote = remoteExpByKey[le.item.toLowerCase()];
        final remoteTs = remote?['timestamp']?.toString() ?? '';
        if (remote == null || le.timestamp.compareTo(remoteTs) > 0) {
          await apiService.storeExpiry(
            item: le.item,
            category: le.category,
            expiryDate: le.expiryDate,
            source: le.source,
          );
        }
      }
    } catch (e) {
      debugPrint('[SYNC] Backend sync skipped: $e');
    }
  }

  static bool _isAffirmative(String qLower) {
    return RegExp(r'\b(yes|yeah|yep|yup|confirm|save|save it|ok|okay|sure|please save|correct|do it)\b')
        .hasMatch(qLower);
  }

  static bool _isNegative(String qLower) {
    return RegExp(r'\b(no|nope|nah|cancel|skip|do not|dont|don\x27t|abort|stop)\b').hasMatch(qLower);
  }

  Future<AssistantDispatchResult> _persistExpiryAndRespond({
    required String item,
    required String category,
    required String expiryDate,
    required String source,
  }) async {
    final localId = await ExpiryIntelligenceEngine.storeExpiryRecord(
      item: item,
      category: category,
      expiryDate: expiryDate,
      source: source,
    );
    bool backendSaved = false;
    if (!preferOffline) {
      backendSaved = await apiService.storeExpiry(
        item: item,
        category: category,
        expiryDate: expiryDate,
        source: source,
      );
    }

    if (localId <= 0 && !backendSaved) {
      return const AssistantDispatchResult(
        success: false,
        intent: 'EXPIRY_QUERY',
        confidence: 'HIGH',
        responseText: 'Could not save the expiry date to storage. Please try again.',
        usedOfflineFallback: true,
      );
    }

    await notificationService.scheduleExpiryReminders(
      itemName: item,
      rawExpiryDate: expiryDate,
    );
    final parsed = ExpiryIntelligenceEngine.parseExpiryDate(expiryDate);
    final statusLabel = parsed != null
        ? ExpiryIntelligenceEngine.computeStatus(parsed).status.replaceAll('_', ' ')
        : 'saved';
    final msg = 'Registered $item expiring on $expiryDate. Status: $statusLabel.';
    _lastSpokenResponse = msg;
    return AssistantDispatchResult(
      success: true,
      intent: 'EXPIRY_QUERY',
      confidence: 'HIGH',
      responseText: msg,
      usedOfflineFallback: !backendSaved,
    );
  }

  Future<AssistantDispatchResult?> _handlePendingAction({
    required String cleanQuery,
    required Uint8List? imageBytes,
  }) async {
    final pending = _pendingAction;
    if (pending == null) return null;

    final qLower = cleanQuery.toLowerCase().trim();

    if (pending.type == PendingActionType.confirmExpiry) {
      if (_isNegative(qLower)) {
        _pendingAction = null;
        const msg = 'Okay, I did not save that expiry date.';
        _lastSpokenResponse = msg;
        return const AssistantDispatchResult(
          success: true,
          intent: 'EXPIRY_QUERY',
          confidence: 'HIGH',
          responseText: msg,
          usedOfflineFallback: false,
        );
      }

      if (_isAffirmative(qLower)) {
        final expDate = pending.expiryDate;
        _pendingAction = null;
        if (expDate == null || expDate.isEmpty) {
          return const AssistantDispatchResult(
            success: false,
            intent: 'EXPIRY_QUERY',
            confidence: 'HIGH',
            responseText: 'The expiry date was unclear, so nothing was saved.',
            usedOfflineFallback: false,
          );
        }
        return await _persistExpiryAndRespond(
          item: pending.item,
          category: pending.category,
          expiryDate: expDate,
          source: pending.source ?? 'Voice Confirmed',
        );
      }

      final correctedDate = ExpiryIntelligenceEngine.parseExpiryDate(cleanQuery);
      if (correctedDate != null) {
        final iso = ExpiryIntelligenceEngine.formatIsoDate(correctedDate);
        _pendingAction = null;
        return await _persistExpiryAndRespond(
          item: pending.item,
          category: pending.category,
          expiryDate: iso,
          source: pending.source ?? 'Voice Corrected',
        );
      }

      // If pending item had a generic name ("medicine") and user replied with the medicine name (e.g. "Paracetamol")
      if (pending.isGenericName && pending.expiryDate != null && cleanQuery.split(RegExp(r'\s+')).length <= 4) {
        final medName = cleanQuery
            .replaceFirst(RegExp(r'^(?:it is|its|it\x27s|the medicine is|called)\s+', caseSensitive: false), '')
            .trim();
        if (medName.isNotEmpty) {
          _pendingAction = null;
          return await _persistExpiryAndRespond(
            item: medName,
            category: 'medicine',
            expiryDate: pending.expiryDate!,
            source: 'Voice Clarified',
          );
        }
      }

      _pendingAction = null;
      return null;
    }

    if (pending.type == PendingActionType.clarifyExpiryDate) {
      if (_isNegative(qLower)) {
        _pendingAction = null;
        const msg = 'Cancelled expiry recording.';
        _lastSpokenResponse = msg;
        return const AssistantDispatchResult(
          success: true,
          intent: 'EXPIRY_QUERY',
          confidence: 'HIGH',
          responseText: msg,
          usedOfflineFallback: false,
        );
      }

      final stmt = ExpiryIntelligenceEngine.extractExpiryStatement(cleanQuery);
      if (stmt != null && stmt.expiryDate != null) {
        final chosenItem = stmt.isGenericName ? pending.item : stmt.item;
        _pendingAction = null;
        return await _persistExpiryAndRespond(
          item: chosenItem,
          category: pending.category,
          expiryDate: stmt.expiryDate!,
          source: 'Voice Clarified',
        );
      }

      final parsed = ExpiryIntelligenceEngine.parseExpiryDate(cleanQuery);
      if (parsed != null) {
        final iso = ExpiryIntelligenceEngine.formatIsoDate(parsed);
        _pendingAction = null;
        return await _persistExpiryAndRespond(
          item: pending.item,
          category: pending.category,
          expiryDate: iso,
          source: 'Voice Clarified',
        );
      }

      const msg = 'I still could not parse a valid date. Please say a date like December 15, 2026, or say cancel.';
      _lastSpokenResponse = msg;
      return const AssistantDispatchResult(
        success: true,
        intent: 'EXPIRY_QUERY',
        confidence: 'HIGH',
        responseText: msg,
        usedOfflineFallback: false,
        clarificationRequested: true,
      );
    }

    if (pending.type == PendingActionType.clarifyMemoryItem) {
      if (_isNegative(qLower)) {
        _pendingAction = null;
        const msg = 'Cancelled saving to visual memory.';
        _lastSpokenResponse = msg;
        return const AssistantDispatchResult(
          success: true,
          intent: 'MEMORY_STORE',
          confidence: 'HIGH',
          responseText: msg,
          usedOfflineFallback: false,
        );
      }

      String synthesizedQuery;
      if (pending.item.isNotEmpty && !qLower.contains(pending.item.toLowerCase())) {
        final cleanedLoc = cleanQuery.replaceFirst(RegExp(r'^(?:it is|its|it\x27s|kept|placed)\s+', caseSensitive: false), '').trim();
        final hasPrep = RegExp(r'^(?:on|at|in|near|under|by|inside)\b', caseSensitive: false).hasMatch(cleanedLoc);
        synthesizedQuery = hasPrep
            ? 'Remember my ${pending.item} is $cleanedLoc'
            : 'Remember my ${pending.item} is at $cleanedLoc';
      } else {
        synthesizedQuery = qLower.startsWith('remember') ? cleanQuery : 'Remember that $cleanQuery';
      }

      final outcome = await VisualMemoryEngine.storeFromQueryStructured(
        synthesizedQuery,
        detections: pending.detections,
        embedding: pending.embedding,
      );

      if (outcome.saved && outcome.record != null) {
        bool backendSaved = false;
        if (!preferOffline) {
          backendSaved = await apiService.storeMemory(
            objectName: outcome.record!.objectName,
            userDefinedName: outcome.record!.userDefinedName,
            locationContext: outcome.record!.locationContext,
            description: outcome.record!.description,
            confidence: outcome.record!.confidence,
            embedding: outcome.record!.embedding,
          );
        }
        _pendingAction = null;
        _lastSpokenResponse = outcome.responseText;
        return AssistantDispatchResult(
          success: true,
          intent: 'MEMORY_STORE',
          confidence: 'HIGH',
          responseText: outcome.responseText,
          usedOfflineFallback: !backendSaved,
        );
      }

      if (outcome.needsClarification) {
        return AssistantDispatchResult(
          success: true,
          intent: 'MEMORY_STORE',
          confidence: 'HIGH',
          responseText: outcome.responseText,
          usedOfflineFallback: false,
          clarificationRequested: true,
        );
      }

      _pendingAction = null;
      return AssistantDispatchResult(
        success: false,
        intent: 'MEMORY_STORE',
        confidence: 'HIGH',
        responseText: outcome.responseText,
        usedOfflineFallback: true,
      );
    }

    return null;
  }

  Future<AssistantDispatchResult> handleQuery({
    required String query,
    Uint8List? imageBytes,
    String? imagePath,
  }) async {
    final cleanQuery = query.trim();
    if (cleanQuery.isEmpty) {
      const msg = 'I did not hear anything. Please tap the microphone and repeat your command.';
      return const AssistantDispatchResult(
        success: false,
        intent: 'UNKNOWN',
        confidence: 'LOW',
        responseText: msg,
        usedOfflineFallback: false,
        clarificationRequested: true,
      );
    }
    final qLower = cleanQuery.toLowerCase();

    // 0. Resolve any pending voice confirmation or clarification first
    final pendingResult = await _handlePendingAction(
      cleanQuery: cleanQuery,
      imageBytes: imageBytes,
    );
    if (pendingResult != null) {
      return pendingResult;
    }

    // 1. Run Adaptive Router
    final routingDecision = await adaptiveRouter.routeQuery(cleanQuery);
    final intentResult = routingDecision.intentResult;
    debugPrint(
      '[ROUTER] Intent=${intentResult.rawIntentLabel} (${intentResult.confidenceLevel}, '
      'p=${intentResult.probability.toStringAsFixed(3)}) -> ${routingDecision.targetModuleName} '
      '[${routingDecision.decisionType.name}]',
    );

    // 2. Local zero-latency App Control handling
    if (intentResult.intent == IntentCategory.appControl) {
      final ctrlResponse = await _handleAppControl(qLower);
      return AssistantDispatchResult(
        success: true,
        intent: intentResult.rawIntentLabel,
        confidence: intentResult.confidenceLevel,
        responseText: ctrlResponse,
        usedOfflineFallback: false,
        activeTask: taskStateMachine.activeSession,
      );
    }

    // 3. Check if an active multi-step task should continue
    final bool isTaskContinuation = taskStateMachine.hasActiveTask &&
        (intentResult.intent == IntentCategory.taskAssistance ||
            intentResult.intent == IntentCategory.routineQuery ||
            qLower.contains('next') ||
            qLower.contains('continue') ||
            qLower.contains('found it') ||
            qLower == 'done' ||
            qLower.contains('cancel') ||
            qLower.contains('stop task') ||
            taskStateMachine.activeSession?.phase == TaskPhase.awaitingTarget);

    // 4. Low-confidence clarification gate (NEVER fall back silently to scene description)
    if (routingDecision.requiresClarification && !isTaskContinuation) {
      final clarification = routingDecision.clarificationQuestion ??
          'I did not understand your command clearly. Please repeat what you would like me to do.';
      _lastSpokenResponse = clarification;
      return AssistantDispatchResult(
        success: true,
        intent: intentResult.rawIntentLabel,
        confidence: intentResult.confidenceLevel,
        responseText: clarification,
        usedOfflineFallback: false,
        clarificationRequested: true,
        activeTask: taskStateMachine.activeSession,
      );
    }

    // Generate image embedding for visual memory queries when image is present
    List<double> embedding = const [];
    if (imageBytes != null &&
        imageBytes.isNotEmpty &&
        (intentResult.intent == IntentCategory.memoryStore ||
            intentResult.intent == IntentCategory.memoryRetrieve)) {
      embedding = await embeddingService.generateEmbedding(imageBytes);
    }

    final String? imageB64 =
        (imageBytes != null && imageBytes.isNotEmpty) ? base64Encode(imageBytes) : null;

    // 5. Try FastAPI Backend first unless preferOffline is enabled
    if (!preferOffline) {
      final backendResponse = await apiService.processQuery(
        query: cleanQuery,
        imageB64: imageB64,
        intentHint: intentResult.rawIntentLabel,
        confidence: intentResult.confidenceLevel,
        queryEmbedding: embedding,
      );

      if (backendResponse.success) {
        final detections = _parseBackendDetections(backendResponse.data);
        await _syncBackendSideEffects(
          query: cleanQuery,
          intentLabel: backendResponse.intent,
          data: backendResponse.data,
          detections: detections,
          embedding: embedding,
        );
        _lastSpokenResponse = backendResponse.responseText;
        return AssistantDispatchResult(
          success: true,
          intent: backendResponse.intent,
          confidence: intentResult.confidenceLevel,
          responseText: backendResponse.responseText,
          usedOfflineFallback: false,
          clarificationRequested: backendResponse.data['needs_clarification'] == true,
          awaitingConfirmation: _pendingAction?.type == PendingActionType.confirmExpiry,
          activeTask: taskStateMachine.activeSession,
          detections: detections,
        );
      }

      final bool isConnectivityFailure = backendResponse.failureType == ApiFailureType.socketError ||
          backendResponse.failureType == ApiFailureType.timeout ||
          backendResponse.failureType == ApiFailureType.networkOrCors ||
          backendResponse.failureType == ApiFailureType.serverError ||
          backendResponse.failureType == ApiFailureType.notFound;

      if (!isConnectivityFailure) {
        return AssistantDispatchResult(
          success: false,
          intent: backendResponse.intent,
          confidence: intentResult.confidenceLevel,
          responseText: backendResponse.responseText,
          usedOfflineFallback: false,
          activeTask: taskStateMachine.activeSession,
        );
      }

      debugPrint(
        '[ORCHESTRATOR] Backend unreachable (${backendResponse.failureType.name}). '
        'Executing on-device offline pipeline.',
      );
    }

    // 6. Graceful On-Device Offline Pipeline
    return await _executeOfflinePipeline(
      query: cleanQuery,
      intent: isTaskContinuation ? IntentCategory.taskAssistance : intentResult.intent,
      rawIntentLabel: intentResult.rawIntentLabel,
      confidenceLevel: intentResult.confidenceLevel,
      imageBytes: imageBytes,
      imagePath: imagePath,
      embedding: embedding,
    );
  }

  Future<String> _handleAppControl(String qLower) async {
    if (qLower.contains('update') || qLower.contains('latest version')) {
      return 'Checking online for OmniSense app updates.';
    }
    if (qLower.contains('cancel') || qLower.contains('reset')) {
      _pendingAction = null;
      final res = taskStateMachine.cancelActiveTask();
      if (!preferOffline) {
        await apiService.cancelTask();
      }
      return res.responseText;
    }
    if (qLower.contains('repeat') ||
        qLower.contains('again') ||
        qLower.contains('what did you say') ||
        qLower.contains('pardon')) {
      return _lastSpokenResponse.trim().isNotEmpty
          ? _lastSpokenResponse
          : 'Nothing has been spoken yet.';
    }
    if (qLower.contains('slower')) {
      await ttsService.setSpeechRate(0.35);
      return 'Speech rate lowered.';
    }
    if (qLower.contains('faster')) {
      await ttsService.setSpeechRate(0.65);
      return 'Speech rate increased.';
    }
    if (qLower.contains('volume')) {
      await ttsService.setVolume(1.0);
      return 'Speech volume set to maximum.';
    }
    await ttsService.stop();
    return 'Audio playback stopped.';
  }

  Future<void> _syncBackendSideEffects({
    required String query,
    required String intentLabel,
    required Map<String, dynamic> data,
    required List<Detection> detections,
    required List<double> embedding,
  }) async {
    final pendingConf = data['pending_confirmation'];
    if (pendingConf is Map<String, dynamic> && pendingConf['type'] == 'confirm_expiry') {
      _pendingAction = PendingVoiceAction(
        type: PendingActionType.confirmExpiry,
        item: pendingConf['item']?.toString() ?? 'Scanned Product',
        category: pendingConf['category']?.toString() ?? 'general',
        expiryDate: pendingConf['expiry_date']?.toString(),
        rawExpiryText: pendingConf['raw_expiry_text']?.toString(),
        source: pendingConf['source']?.toString() ?? 'OCR Extraction',
        isGenericName: pendingConf['is_generic_name'] == true,
      );
    }

    if (data['needs_clarification'] == true) {
      if (intentLabel == 'MEMORY_STORE') {
        _pendingAction = PendingVoiceAction(
          type: PendingActionType.clarifyMemoryItem,
          item: data['pending_item']?.toString() ?? '',
          detections: detections,
          embedding: embedding,
        );
      } else if (intentLabel == 'EXPIRY_QUERY') {
        _pendingAction = PendingVoiceAction(
          type: PendingActionType.clarifyExpiryDate,
          item: data['pending_item']?.toString() ?? 'medicine',
          category: 'medicine',
        );
      }
    }

    final deletedMem = data['deleted_memory_item']?.toString();
    if (deletedMem != null && deletedMem.isNotEmpty) {
      await VisualMemoryEngine.deleteMemoryByName(deletedMem);
    }

    final deletedExp = data['deleted_expiry_item']?.toString();
    if (deletedExp != null && deletedExp.isNotEmpty) {
      await ExpiryIntelligenceEngine.deleteExpiryByName(deletedExp);
      await notificationService.cancelItemReminders(deletedExp);
    }

    final memRecord = data['memory_record'];
    if (memRecord is Map<String, dynamic>) {
      await VisualMemoryEngine.storeObjectMemory(
        objectName: memRecord['object_name']?.toString() ?? 'object',
        userDefinedName: memRecord['user_defined_name']?.toString() ?? 'object',
        locationContext: memRecord['location_context']?.toString() ?? 'in front of you',
        description: memRecord['description']?.toString() ?? '',
        confidence: (memRecord['confidence'] as num?)?.toDouble() ?? 0.90,
        embedding: embedding,
      );
    }

    if (intentLabel == 'PRIVACY_REQUEST') {
      _pendingAction = null;
      await VisualMemoryEngine.clearAllMemories();
      await ExpiryIntelligenceEngine.clearAllExpiryItems();
      await ChangeDetectionEngine.clearBaselines();
      await notificationService.cancelAll();
    }

    final autoSaved = data['auto_saved_expiry'];
    if (autoSaved is Map<String, dynamic>) {
      final item = autoSaved['item'] as String? ?? 'Scanned Item';
      final category = autoSaved['category'] as String? ?? 'general';
      final expiryDate = autoSaved['expiry_date'] as String? ?? '';
      if (expiryDate.isNotEmpty) {
        final localId = await ExpiryIntelligenceEngine.storeExpiryRecord(
          item: item,
          category: category,
          expiryDate: expiryDate,
          source: 'Backend OCR Sync',
        );
        if (localId > 0) {
          await notificationService.scheduleExpiryReminders(
            itemName: item,
            rawExpiryDate: expiryDate,
          );
        }
      }
    }

    final taskState = data['task_state'];
    if (taskState is Map<String, dynamic>) {
      taskStateMachine.syncExternalTaskState(taskState);
    }
  }

  List<Detection> _parseBackendDetections(Map<String, dynamic> data) {
    final rawList = data['objects'];
    if (rawList is! List) return const [];
    final List<Detection> out = [];
    for (final item in rawList) {
      if (item is! Map) continue;
      final label = item['label']?.toString() ?? 'object';
      final conf = (item['confidence'] as num?)?.toDouble() ?? 0.5;
      final boxMap = item['boundingBox'];
      if (boxMap is Map) {
        out.add(
          Detection(
            label: label,
            confidence: conf,
            boundingBox: BoundingBox(
              left: (boxMap['left'] as num?)?.toDouble() ?? 0.0,
              top: (boxMap['top'] as num?)?.toDouble() ?? 0.0,
              right: (boxMap['right'] as num?)?.toDouble() ?? 0.0,
              bottom: (boxMap['bottom'] as num?)?.toDouble() ?? 0.0,
            ),
          ),
        );
      }
    }
    return out;
  }

  Future<AssistantDispatchResult> _executeOfflinePipeline({
    required String query,
    required IntentCategory intent,
    required String rawIntentLabel,
    required String confidenceLevel,
    Uint8List? imageBytes,
    String? imagePath,
    required List<double> embedding,
  }) async {
    final bool hasImage = imageBytes != null && imageBytes.isNotEmpty;
    List<Detection> detections = const [];
    String rawOcrText = '';

    Future<List<Detection>> ensureDetections() async {
      if (detections.isNotEmpty || !hasImage) return detections;
      detections = await objectDetector.detect(imageBytes);
      return detections;
    }

    Future<String> ensureOcr() async {
      if (rawOcrText.isNotEmpty || !hasImage) return rawOcrText;
      rawOcrText = await onDeviceOcrService.extractTextFromBytes(
        imageBytes,
        filePath: imagePath,
      );
      return rawOcrText;
    }

    String responseText;
    bool clarificationRequested = false;
    bool awaitingConfirmation = false;

    switch (intent) {
      case IntentCategory.privacyRequest:
        _pendingAction = null;
        final memCleared = await VisualMemoryEngine.clearAllMemories();
        final expCleared = await ExpiryIntelligenceEngine.clearAllExpiryItems();
        final baseCleared = await ChangeDetectionEngine.clearBaselines();
        await notificationService.cancelAll();
        responseText =
            'Cleared $memCleared memory record(s), $expCleared expiry record(s), and $baseCleared scene baseline(s).';
        break;

      case IntentCategory.taskAssistance:
      case IntentCategory.routineQuery:
        await ensureDetections();
        if (TaskStateMachine.detectTaskType(query) == TaskType.guidedDocumentRead ||
            TaskStateMachine.detectTaskType(query) == TaskType.guidedExpiryCheck ||
            taskStateMachine.activeSession?.taskType == TaskType.guidedDocumentRead ||
            taskStateMachine.activeSession?.taskType == TaskType.guidedExpiryCheck) {
          await ensureOcr();
        }
        final gridSig = hasImage ? ChangeDetectionEngine.computeGridSignature(imageBytes) : const <double>[];
        final stepRes = await taskStateMachine.startOrAdvance(
          query: query,
          detections: detections,
          rawOcrText: rawOcrText,
          currentGridSignature: gridSig,
        );
        if (stepRes.autoSavedExpiryItem != null && stepRes.autoSavedExpiryDate != null) {
          await notificationService.scheduleExpiryReminders(
            itemName: stepRes.autoSavedExpiryItem!,
            rawExpiryDate: stepRes.autoSavedExpiryDate!,
          );
        }
        responseText = stepRes.responseText;
        break;

      case IntentCategory.memoryStore:
        await ensureDetections();
        List<double> storeEmbedding = embedding;
        if (hasImage && detections.isNotEmpty && embeddingService is MobileEmbeddingService) {
          final cropMatches = SpatialReasoningEngine.findMatchingDetections(query, detections);
          final targetBox = cropMatches.isNotEmpty ? cropMatches.first.boundingBox : detections.first.boundingBox;
          final cropEmb = await (embeddingService as MobileEmbeddingService).generateCropEmbedding(imageBytes, targetBox);
          if (cropEmb.isNotEmpty) {
            storeEmbedding = cropEmb;
          }
        }
        final outcome = await VisualMemoryEngine.storeFromQueryStructured(
          query,
          detections: detections,
          embedding: storeEmbedding,
        );
        if (outcome.needsClarification) {
          clarificationRequested = true;
          _pendingAction = PendingVoiceAction(
            type: PendingActionType.clarifyMemoryItem,
            item: outcome.pendingItem,
            detections: detections,
            embedding: storeEmbedding,
          );
        }
        responseText = outcome.responseText;
        break;

      case IntentCategory.memoryRetrieve:
        final memResponse = await VisualMemoryEngine.retrieveObjectLocation(
          query,
          queryEmbedding: embedding,
        );
        if (memResponse.contains('last recorded') || memResponse.contains('remembered items are')) {
          responseText = memResponse;
          break;
        }
        final qLower = query.toLowerCase();
        if (hasImage &&
            !qLower.contains('remember') &&
            !qLower.contains('list') &&
            !qLower.contains('previously') &&
            !qLower.contains('recorded')) {
          final dets = await ensureDetections();
          final liveMatches = SpatialReasoningEngine.findMatchingDetections(query, dets);
          if (liveMatches.isNotEmpty) {
            final liveMatch = liveMatches.first;
            final dir = SpatialReasoningEngine.formatSpokenSpatialDirection(
              SpatialReasoningEngine.calculateSpatialGridPosition(liveMatch.boundingBox),
            );
            final prox = SpatialReasoningEngine.describeProximity(liveMatch.boundingBox);
            responseText = 'I see your ${liveMatch.label} right now $dir ($prox).';
            break;
          }
        }
        responseText = memResponse;
        break;

      case IntentCategory.expiryQuery:
        final qExpClean = query.trim().replaceAll(RegExp(r'[.!?]+$'), '');
        final delExpMatch = RegExp(
          r'^(?:delete|remove)\s+(?:my\s+|the\s+)?([a-z0-9\s]+?)(?:\s+from\s+expiry(?:\s+tracking)?|\s+expiry|\s+medicine)?$',
          caseSensitive: false,
        ).firstMatch(qExpClean);
        if (delExpMatch != null) {
          final targetName = delExpMatch.group(1)!.trim();
          final delOut = await ExpiryIntelligenceEngine.deleteExpiryByName(targetName);
          if (delOut.deleted) {
            await notificationService.cancelItemReminders(targetName);
          }
          responseText = delOut.responseText;
          break;
        }
        StructuredDocumentResult? docFromOcr;
        if (hasImage) {
          final text = await ensureOcr();
          if (text.isNotEmpty) {
            docFromOcr = ocrDocumentEngine.processDocument(text);
          }
        }
        final verbal = ExpiryIntelligenceEngine.extractExpiryStatement(
          query,
          detectedMedicineName: docFromOcr?.detectedItemName,
        );
        if (verbal != null) {
          if (verbal.needsClarification) {
            if (docFromOcr?.extractedExpiryDate != null) {
              var medName = verbal.item;
              if (verbal.isGenericName && docFromOcr?.detectedItemName != null) {
                medName = docFromOcr!.detectedItemName!;
              }
              final savedRes = await _persistExpiryAndRespond(
                item: medName,
                category: 'medicine',
                expiryDate: docFromOcr!.extractedExpiryDate!,
                source: 'Offline OCR + Voice',
              );
              responseText = savedRes.responseText;
            } else {
              clarificationRequested = true;
              _pendingAction = PendingVoiceAction(
                type: PendingActionType.clarifyExpiryDate,
                item: verbal.item,
                category: verbal.category,
              );
              responseText = verbal.rawExpiryText.isNotEmpty
                  ? 'I heard you mention ${verbal.item}, but the expiry date "${verbal.rawExpiryText}" was unclear. Please repeat the exact expiry date.'
                  : 'What is the expiry date for ${verbal.item}? Please say a date like December 15, 2026.';
            }
          } else if (verbal.isGenericName) {
            awaitingConfirmation = true;
            _pendingAction = PendingVoiceAction(
              type: PendingActionType.confirmExpiry,
              item: verbal.item,
              category: verbal.category,
              expiryDate: verbal.expiryDate,
              rawExpiryText: verbal.rawExpiryText,
              source: 'Voice Input',
              isGenericName: true,
            );
            responseText =
                'I heard this medicine expires on ${verbal.expiryDate}. Tell me the medicine name to save it under that name, or say yes to save it as medicine.';
          } else {
            final savedRes = await _persistExpiryAndRespond(
              item: verbal.item,
              category: verbal.category,
              expiryDate: verbal.expiryDate!,
              source: 'Voice Registration',
            );
            responseText = savedRes.responseText;
          }
          break;
        }
        if (docFromOcr?.extractedExpiryDate != null) {
          final item = docFromOcr!.detectedItemName ?? 'Scanned Medicine';
          final savedRes = await _persistExpiryAndRespond(
            item: item,
            category: docFromOcr.category.name,
            expiryDate: docFromOcr.extractedExpiryDate!,
            source: 'Offline OCR',
          );
          responseText = savedRes.responseText;
          break;
        }
        responseText = await ExpiryIntelligenceEngine.processExpiryQuery(query);
        break;

      case IntentCategory.changeDetection:
        if (!hasImage) {
          responseText = 'Please capture a camera frame to compare against your scene baseline.';
        } else {
          final dets = await ensureDetections();
          final sig = ChangeDetectionEngine.computeGridSignature(imageBytes);
          final diff = await ChangeDetectionEngine.compareWithBaseline(
            currentDetections: dets,
            currentGridSignature: sig,
            query: query,
          );
          responseText = diff.summary;
        }
        break;

      case IntentCategory.documentReading:
      case IntentCategory.medicineReading:
      case IntentCategory.foodLabelReading:
      case IntentCategory.billReading:
        if (!hasImage) {
          responseText = 'Please capture a camera frame to read text.';
        } else {
          final text = await ensureOcr();
          final doc = ocrDocumentEngine.processDocument(text);
          if (doc.extractedExpiryDate != null) {
            final item = doc.detectedItemName ?? 'Scanned Product';
            awaitingConfirmation = true;
            _pendingAction = PendingVoiceAction(
              type: PendingActionType.confirmExpiry,
              item: item,
              category: doc.category.name,
              expiryDate: doc.extractedExpiryDate,
              rawExpiryText: doc.extractedExpiryDate,
              source: 'Offline OCR',
            );
            responseText =
                '${doc.summarySpeech} Say yes if you want me to save the expiry date ${doc.extractedExpiryDate}.';
          } else {
            responseText = doc.summarySpeech;
          }
        }
        break;

      case IntentCategory.hazardQuery:
        if (!hasImage) {
          responseText = 'Please capture a camera frame to check for obstacles.';
        } else {
          final dets = await ensureDetections();
          responseText = SpatialReasoningEngine.describeHazards(dets, _hazardLabels);
        }
        break;

      case IntentCategory.objectIdentification:
        if (hasImage) {
          final dets = await ensureDetections();
          final liveAns = SpatialReasoningEngine.answerObjectQuery(query, dets);
          if (!liveAns.contains('could not find') && !liveAns.contains('do not detect')) {
            responseText = liveAns;
            break;
          }
          final memAns = await VisualMemoryEngine.retrieveObjectLocation(query, queryEmbedding: embedding);
          responseText = memAns.contains('last recorded') ? memAns : liveAns;
        } else {
          final memAns = await VisualMemoryEngine.retrieveObjectLocation(query, queryEmbedding: embedding);
          responseText = memAns.contains('last recorded')
              ? memAns
              : 'No camera image was provided, and that item is not in visual memory yet.';
        }
        break;

      case IntentCategory.generalQuery:
        final isCapabilityOrHelp = RegExp(
          r'^(?:how do i|how does|how can i|what can you do|what can you help|what can omnisense|what features|what commands|help$)',
        ).hasMatch(query.trim().toLowerCase());
        if (!hasImage || isCapabilityOrHelp) {
          responseText =
              'OmniSense can describe scenes, locate objects, read medicines, receipts, and food labels, remember items, track expiry dates, detect changes, and guide you step by step.';
        } else {
          final dets = await ensureDetections();
          responseText = SpatialReasoningEngine.generateSceneDescription(dets);
        }
        break;

      default:
        if (!hasImage) {
          responseText = 'No camera frame was captured. Please try again.';
        } else {
          final qLower = query.toLowerCase();
          final wantsLightOrColor = qLower.contains('color') ||
              qLower.contains('colour') ||
              qLower.contains('light') ||
              qLower.contains('bright') ||
              qLower.contains('dark');
          final dets = await ensureDetections();
          if (wantsLightOrColor) {
            final lightInfo = ImageQualityChecker.describeLightingAndColors(imageBytes);
            final objPart = dets.isEmpty ? '' : ' ${SpatialReasoningEngine.generateSceneDescription(dets)}';
            responseText = '${lightInfo.spokenSummary}$objPart';
          } else {
            responseText = SpatialReasoningEngine.generateSceneDescription(dets);
          }
          if (await ChangeDetectionEngine.getBaseline() == null) {
            await ChangeDetectionEngine.saveBaseline(
              detections: dets,
              gridSignature: ChangeDetectionEngine.computeGridSignature(imageBytes),
            );
          }
        }
        break;
    }

    _lastSpokenResponse = responseText;
    return AssistantDispatchResult(
      success: true,
      intent: rawIntentLabel,
      confidence: confidenceLevel,
      responseText: responseText,
      usedOfflineFallback: true,
      clarificationRequested: clarificationRequested,
      awaitingConfirmation: awaitingConfirmation,
      activeTask: taskStateMachine.activeSession,
      detections: detections,
    );
  }
}
