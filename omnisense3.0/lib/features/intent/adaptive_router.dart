import '../../core/constants/app_constants.dart';
import '../../ml/intent_classifier/intent_classifier_interface.dart';
import '../../ml/intent_classifier/on_device_intent_classifier.dart';

enum RoutingDecisionType { directExecution, validatedExecution, clarificationRequired }

class RoutingDecision {
  final IntentResult intentResult;
  final RoutingDecisionType decisionType;
  final String targetModuleName;
  final String? clarificationQuestion;

  const RoutingDecision({
    required this.intentResult,
    required this.decisionType,
    required this.targetModuleName,
    this.clarificationQuestion,
  });

  bool get requiresClarification => decisionType == RoutingDecisionType.clarificationRequired;
}

class AdaptiveRouter {
  final IntentClassifier _intentClassifier;

  AdaptiveRouter({IntentClassifier? classifier})
      : _intentClassifier = classifier ?? OnDeviceIntentClassifier();

  Future<void> initialize() async {
    await _intentClassifier.initialize();
  }

  /// Evaluates user query through ML classifier & confidence calibration matrix
  Future<RoutingDecision> routeQuery(String userQuery) async {
    final intentResult = await _intentClassifier.classify(userQuery);

    final String moduleName = _getModuleName(intentResult.intent);

    if (intentResult.confidenceLevel == 'HIGH') {
      return RoutingDecision(
        intentResult: intentResult,
        decisionType: RoutingDecisionType.directExecution,
        targetModuleName: moduleName,
      );
    } else if (intentResult.confidenceLevel == 'MEDIUM') {
      return RoutingDecision(
        intentResult: intentResult,
        decisionType: RoutingDecisionType.validatedExecution,
        targetModuleName: moduleName,
      );
    } else {
      // LOW Confidence: Generate Active Perception Clarification
      final String clarification = _generateClarificationQuestion(intentResult);
      return RoutingDecision(
        intentResult: intentResult,
        decisionType: RoutingDecisionType.clarificationRequired,
        targetModuleName: moduleName,
        clarificationQuestion: clarification,
      );
    }
  }

  String _getModuleName(IntentCategory intent) {
    switch (intent) {
      case IntentCategory.sceneDescription:
      case IntentCategory.objectIdentification:
      case IntentCategory.hazardQuery:
      case IntentCategory.changeDetection:
        return 'Vision & Spatial Reasoning Engine';

      case IntentCategory.documentReading:
      case IntentCategory.medicineReading:
      case IntentCategory.foodLabelReading:
      case IntentCategory.billReading:
        return 'OCR & Document Intelligence Engine';

      case IntentCategory.memoryStore:
      case IntentCategory.memoryRetrieve:
        return 'Visual Memory Engine';

      case IntentCategory.expiryQuery:
        return 'Expiry Intelligence Engine';

      case IntentCategory.taskAssistance:
        return 'Multi-Step Task State Machine';

      case IntentCategory.routineQuery:
      case IntentCategory.generalQuery:
      case IntentCategory.appControl:
      case IntentCategory.privacyRequest:
        return 'System Control Engine';

      case IntentCategory.unknown:
        return 'General Vision Processor';
    }
  }

  String _generateClarificationQuestion(IntentResult result) {
    switch (result.intent) {
      case IntentCategory.documentReading:
      case IntentCategory.medicineReading:
      case IntentCategory.foodLabelReading:
      case IntentCategory.billReading:
        return 'Would you like me to read text from a document or identify an object?';

      case IntentCategory.memoryRetrieve:
      case IntentCategory.memoryStore:
        return 'Would you like me to remember this item or search your visual memory?';

      case IntentCategory.hazardQuery:
      case IntentCategory.sceneDescription:
        return 'Would you like a scene overview or obstacle safety check?';

      case IntentCategory.expiryQuery:
        return 'Would you like to save a new expiry date or check which items are expiring soon?';

      case IntentCategory.changeDetection:
        return 'Would you like to save a scene baseline or check what changed since earlier?';

      case IntentCategory.taskAssistance:
      case IntentCategory.routineQuery:
        return 'Would you like me to guide you step by step to find an item or run a daily check?';

      case IntentCategory.objectIdentification:
        return 'Which object would you like me to locate in front of you?';

      default:
        return 'Could you please rephrase your request? You can ask to describe a scene, read a document, or find an item.';
    }
  }
}
