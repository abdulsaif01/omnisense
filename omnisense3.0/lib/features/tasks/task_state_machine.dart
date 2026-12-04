import '../../ml/object_detector/object_detector_interface.dart';
import '../expiry/expiry_intelligence_engine.dart';
import '../memory/visual_memory_engine.dart';
import '../ocr/ocr_document_engine.dart';
import '../vision/change_detection_engine.dart';
import '../vision/spatial_reasoning_engine.dart';

enum TaskType {
  guidedSearch,
  guidedDocumentRead,
  guidedExpiryCheck,
  routineSweep,
}

enum TaskPhase {
  idle,
  awaitingTarget,
  scanning,
  aligningCamera,
  guidingUser,
  completed,
  cancelled,
}

class ActiveTaskSession {
  final String sessionId;
  final TaskType taskType;
  final String targetItem;
  TaskPhase phase;
  int stepIndex;
  final int totalSteps;

  ActiveTaskSession({
    required this.sessionId,
    required this.taskType,
    required this.targetItem,
    required this.phase,
    required this.stepIndex,
    required this.totalSteps,
  });

  bool get isActive => phase != TaskPhase.idle && phase != TaskPhase.completed && phase != TaskPhase.cancelled;
}

class TaskStepResult {
  final String responseText;
  final ActiveTaskSession session;
  final bool isComplete;
  final String? autoSavedExpiryItem;
  final String? autoSavedExpiryDate;

  const TaskStepResult({
    required this.responseText,
    required this.session,
    required this.isComplete,
    this.autoSavedExpiryItem,
    this.autoSavedExpiryDate,
  });
}

class TaskStateMachine {
  ActiveTaskSession? _activeSession;
  final OCRDocumentEngine _ocrDocumentEngine;

  TaskStateMachine({OCRDocumentEngine? ocrDocumentEngine})
      : _ocrDocumentEngine = ocrDocumentEngine ?? OCRDocumentEngine();

  ActiveTaskSession? get activeSession => _activeSession;
  bool get hasActiveTask => _activeSession != null && _activeSession!.isActive;

  void syncExternalTaskState(Map<String, dynamic>? taskStateJson) {
    if (taskStateJson == null) return;
    final stateStr = (taskStateJson['state'] as String? ?? '').toLowerCase();
    final isComplete = taskStateJson['is_complete'] as bool? ?? false;
    if (isComplete || stateStr == 'completed' || stateStr == 'cancelled') {
      _activeSession = null;
      return;
    }

    final typeStr = (taskStateJson['task_type'] as String? ?? 'guided_search');
    final taskType = switch (typeStr) {
      'guided_document_read' => TaskType.guidedDocumentRead,
      'guided_expiry_check' => TaskType.guidedExpiryCheck,
      'routine_sweep' => TaskType.routineSweep,
      _ => TaskType.guidedSearch,
    };
    _activeSession = ActiveTaskSession(
      sessionId: (taskStateJson['session_id'] as String?) ?? 'backend_task',
      taskType: taskType,
      targetItem: (taskStateJson['target_item'] as String?) ?? '',
      phase: _parsePhase(stateStr),
      stepIndex: (taskStateJson['step_index'] as int?) ?? 1,
      totalSteps: (taskStateJson['total_steps'] as int?) ?? 3,
    );
  }

  TaskPhase _parsePhase(String s) {
    switch (s) {
      case 'awaiting_target':
        return TaskPhase.awaitingTarget;
      case 'aligning_camera':
        return TaskPhase.aligningCamera;
      case 'guiding_user':
        return TaskPhase.guidingUser;
      case 'completed':
        return TaskPhase.completed;
      case 'cancelled':
        return TaskPhase.cancelled;
      default:
        return TaskPhase.scanning;
    }
  }

  static TaskType detectTaskType(String query) {
    final q = query.toLowerCase();
    if (q.contains('routine') || q.contains('morning') || q.contains('daily') || q.contains('sweep')) {
      return TaskType.routineSweep;
    }
    if (q.contains('expiry') || q.contains('expire') || q.contains('expiration')) {
      return TaskType.guidedExpiryCheck;
    }
    if (q.contains('read') ||
        q.contains('scan') ||
        q.contains('document') ||
        q.contains('bill') ||
        q.contains('receipt') ||
        q.contains('medicine') ||
        q.contains('prescription') ||
        q.contains('label')) {
      return TaskType.guidedDocumentRead;
    }
    return TaskType.guidedSearch;
  }

  static String extractTargetItem(String query) {
    final q = query.toLowerCase().trim();
    final patterns = [
      RegExp(r'(?:find|locate|search for|check)\s+(?:my|the|a|an)?\s*([a-z0-9\s]+)'),
      RegExp(r'(?:read|scan)\s+(?:my|the|a|an|this)?\s*([a-z0-9\s]+)'),
    ];
    for (final p in patterns) {
      final m = p.firstMatch(q);
      if (m != null) {
        final cleaned = m.group(1)!
            .replaceAll(RegExp(r'\b(step by step|please|for me|on the table|on the desk)\b'), '')
            .trim();
        if (cleaned.isNotEmpty) return cleaned;
      }
    }
    return '';
  }

  TaskStepResult cancelActiveTask() {
    final prev = _activeSession;
    final session = ActiveTaskSession(
      sessionId: prev?.sessionId ?? 'none',
      taskType: prev?.taskType ?? TaskType.guidedSearch,
      targetItem: prev?.targetItem ?? '',
      phase: TaskPhase.cancelled,
      stepIndex: prev?.stepIndex ?? 0,
      totalSteps: prev?.totalSteps ?? 0,
    );
    _activeSession = null;
    return TaskStepResult(
      responseText: prev != null
          ? 'Cancelled your active ${prev.taskType.name} task.'
          : 'There is no active task to cancel.',
      session: session,
      isComplete: true,
    );
  }

  Future<TaskStepResult> startOrAdvance({
    required String query,
    required List<Detection> detections,
    required String rawOcrText,
    List<double> currentGridSignature = const [],
  }) async {
    final qLower = query.toLowerCase().trim();
    if (qLower.contains('cancel') || qLower.contains('stop task') || qLower.contains('abort')) {
      return cancelActiveTask();
    }

    if (_activeSession != null &&
        _activeSession!.isActive &&
        (qLower.contains('found it') || qLower == 'done' || qLower.contains('finish task'))) {
      final completed = _activeSession!;
      completed.phase = TaskPhase.completed;
      _activeSession = null;
      return TaskStepResult(
        responseText: completed.targetItem.isNotEmpty
            ? 'Great, marked search for ${completed.targetItem} as complete.'
            : 'Task marked complete.',
        session: completed,
        isComplete: true,
      );
    }

    if (_activeSession == null || !_activeSession!.isActive) {
      final tType = detectTaskType(query);
      final target = extractTargetItem(query);
      _activeSession = ActiveTaskSession(
        sessionId: 'local_${DateTime.now().millisecondsSinceEpoch}',
        taskType: tType,
        targetItem: target,
        phase: TaskPhase.scanning,
        stepIndex: 1,
        totalSteps: tType == TaskType.guidedExpiryCheck ? 2 : 3,
      );
    } else {
      final session = _activeSession!;
      if (session.phase == TaskPhase.awaitingTarget &&
          !qLower.contains('next') &&
          !qLower.contains('continue')) {
        _activeSession = ActiveTaskSession(
          sessionId: session.sessionId,
          taskType: session.taskType,
          targetItem: query.trim(),
          phase: TaskPhase.scanning,
          stepIndex: session.stepIndex + 1,
          totalSteps: session.totalSteps,
        );
      } else {
        session.stepIndex += 1;
      }
    }

    final session = _activeSession!;

    // 1. Routine Sweep
    if (session.taskType == TaskType.routineSweep) {
      final sceneDesc = SpatialReasoningEngine.generateSceneDescription(detections);
      final hazards = detections.where((d) {
        final l = d.label.toLowerCase();
        return const {'chair', 'dining table', 'couch', 'backpack', 'suitcase', 'bottle', 'cup'}.contains(l);
      }).toList();
      final expiring = await ExpiryIntelligenceEngine.getExpiringSoon(withinDays: 7);
      final memories = await VisualMemoryEngine.listAllMemories();

      final parts = <String>[
        'Step 1 Scene Check: $sceneDesc',
        hazards.isNotEmpty
            ? 'Step 2 Path Check: Keep clear of ${hazards.take(3).map((h) => "${h.label} (${SpatialReasoningEngine.formatSpokenSpatialDirection(SpatialReasoningEngine.calculateSpatialGridPosition(h.boundingBox))})").join(", ")}.'
            : 'Step 2 Path Check: No immediate obstacles flagged in view.',
        expiring.isNotEmpty
            ? 'Step 3 Expiry Alert: ${expiring.take(3).map((e) => "${e.item} (${e.expiryDate})").join(", ")}.'
            : 'Step 3 Expiry Alert: No items expiring within 7 days.',
      ];
      if (currentGridSignature.isNotEmpty && await ChangeDetectionEngine.getBaseline() != null) {
        final diff = await ChangeDetectionEngine.compareWithBaseline(
          currentDetections: detections,
          currentGridSignature: currentGridSignature,
        );
        parts.add('Step 4 Room Change Check: ${diff.summary}');
      }
      if (memories.isNotEmpty) {
        parts.add(
          'Saved Essentials: ${memories.first.userDefinedName} was last recorded at ${memories.first.locationContext}.',
        );
      }

      session.phase = TaskPhase.completed;
      _activeSession = null;
      return TaskStepResult(
        responseText: parts.join(' '),
        session: session,
        isComplete: true,
      );
    }

    // 2. Guided Document Reading
    if (session.taskType == TaskType.guidedDocumentRead) {
      if (rawOcrText.trim().isEmpty) {
        session.phase = TaskPhase.aligningCamera;
        return TaskStepResult(
          responseText:
              'Step ${session.stepIndex}: No readable text detected yet. Hold the document 20 to 30 centimeters in front of the camera under good lighting, then tap Next Step.',
          session: session,
          isComplete: false,
        );
      }

      final docResult = _ocrDocumentEngine.processDocument(rawOcrText);
      String savedExpiryNote = '';
      if (docResult.extractedExpiryDate != null) {
        await ExpiryIntelligenceEngine.storeExpiryRecord(
          item: docResult.detectedItemName ?? 'Scanned Item',
          category: docResult.category.name,
          expiryDate: docResult.extractedExpiryDate!,
          source: 'Guided Task OCR',
        );
        savedExpiryNote = ' Saved expiry date ${docResult.extractedExpiryDate} to expiry tracking.';
      }
      session.phase = TaskPhase.completed;
      _activeSession = null;
      return TaskStepResult(
        responseText: 'Document scan complete. ${docResult.summarySpeech}$savedExpiryNote',
        session: session,
        isComplete: true,
        autoSavedExpiryItem: docResult.detectedItemName,
        autoSavedExpiryDate: docResult.extractedExpiryDate,
      );
    }

    // 3. Guided Expiry Check
    if (session.taskType == TaskType.guidedExpiryCheck) {
      if (rawOcrText.trim().isNotEmpty) {
        final docResult = _ocrDocumentEngine.processDocument(rawOcrText);
        if (docResult.extractedExpiryDate != null) {
          final itemName = docResult.detectedItemName ??
              (session.targetItem.isNotEmpty ? session.targetItem : 'Scanned Item');
          await ExpiryIntelligenceEngine.storeExpiryRecord(
            item: itemName,
            category: docResult.category.name,
            expiryDate: docResult.extractedExpiryDate!,
            source: 'Guided Expiry Task',
          );
          session.phase = TaskPhase.completed;
          _activeSession = null;
          return TaskStepResult(
            responseText:
                'Expiry check complete. Detected $itemName with expiry date ${docResult.extractedExpiryDate}, saved to expiry tracking.',
            session: session,
            isComplete: true,
            autoSavedExpiryItem: itemName,
            autoSavedExpiryDate: docResult.extractedExpiryDate,
          );
        }
      }

      session.phase = TaskPhase.aligningCamera;
      final labelHint = session.targetItem.isNotEmpty ? session.targetItem : 'package';
      return TaskStepResult(
        responseText:
            'Step ${session.stepIndex}: I could not read an expiry date yet. Rotate the $labelHint slowly to show the EXP or Best Before label, then tap Next Step.',
        session: session,
        isComplete: false,
      );
    }

    // 4. Guided Object Search
    if (session.targetItem.isEmpty) {
      session.phase = TaskPhase.awaitingTarget;
      return TaskStepResult(
        responseText: 'Step 1: Which item would you like me to help you find? Please say or type the item name.',
        session: session,
        isComplete: false,
      );
    }

    final targetLower = session.targetItem.toLowerCase();
    final matchedList = SpatialReasoningEngine.findMatchingDetections(targetLower, detections);
    final Detection? matched = matchedList.isNotEmpty ? matchedList.first : null;

    if (matched != null) {
      final box = matched.boundingBox;
      final cx = (box.left + box.right) / 2.0;
      final area = (box.right - box.left) * (box.bottom - box.top);
      final spokenDir = SpatialReasoningEngine.formatSpokenSpatialDirection(
        SpatialReasoningEngine.calculateSpatialGridPosition(box),
      );

      if (cx >= 0.33 && cx <= 0.66 && area >= 0.06) {
        session.phase = TaskPhase.completed;
        _activeSession = null;
        return TaskStepResult(
          responseText: 'Target confirmed: Your ${matched.label} is $spokenDir right ahead of you.',
          session: session,
          isComplete: true,
        );
      }

      final hint = cx < 0.33
          ? 'Turn slightly left'
          : (cx > 0.66 ? 'Turn slightly right' : 'Move a step closer');
      session.phase = TaskPhase.guidingUser;
      return TaskStepResult(
        responseText:
            'Step ${session.stepIndex}: I spotted ${matched.label} $spokenDir. $hint and tap Next Step to confirm.',
        session: session,
        isComplete: false,
      );
    }

    String memoryHint = '';
    if (session.stepIndex == 1) {
      final memRes = await VisualMemoryEngine.retrieveObjectLocation(targetLower);
      if (!memRes.contains('could not find') && !memRes.contains('not yet recorded')) {
        memoryHint = ' Memory hint: $memRes';
      }
    }

    final pan = session.stepIndex.isOdd ? 'pan slowly to your left' : 'pan slowly to your right';
    session.phase = TaskPhase.scanning;
    return TaskStepResult(
      responseText:
          'Step ${session.stepIndex}: I do not see "${session.targetItem}" in the current view.$memoryHint Please $pan and tap Next Step.',
      session: session,
      isComplete: false,
    );
  }
}
