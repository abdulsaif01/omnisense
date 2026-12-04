import 'package:flutter_test/flutter_test.dart';
import 'package:omnisense/core/constants/app_constants.dart';
import 'package:omnisense/features/intent/adaptive_router.dart';
import 'package:omnisense/ml/intent_classifier/intent_classifier_interface.dart';

class MockIntentClassifier implements IntentClassifier {
  final IntentCategory mockIntent;
  final double mockProb;
  final String mockConfidence;

  MockIntentClassifier({
    required this.mockIntent,
    required this.mockProb,
    required this.mockConfidence,
  });

  @override
  Future<void> initialize() async {}

  @override
  Future<IntentResult> classify(String userQuery) async {
    return IntentResult(
      intent: mockIntent,
      rawIntentLabel: mockIntent.name.toUpperCase(),
      probability: mockProb,
      confidenceLevel: mockConfidence,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Adaptive Router Unit Tests', () {
    test('High confidence route selects direct execution', () async {
      final mockClf = MockIntentClassifier(
        mockIntent: IntentCategory.medicineReading,
        mockProb: 0.92,
        mockConfidence: 'HIGH',
      );

      final router = AdaptiveRouter(classifier: mockClf);
      final decision = await router.routeQuery('Read medicine bottle');

      expect(decision.decisionType, equals(RoutingDecisionType.directExecution));
      expect(decision.targetModuleName, contains('OCR'));
      expect(decision.requiresClarification, isFalse);
    });

    test('Medium confidence route selects validated execution', () async {
      final mockClf = MockIntentClassifier(
        mockIntent: IntentCategory.objectIdentification,
        mockProb: 0.65,
        mockConfidence: 'MEDIUM',
      );

      final router = AdaptiveRouter(classifier: mockClf);
      final decision = await router.routeQuery('Is there a bottle?');

      expect(decision.decisionType, equals(RoutingDecisionType.validatedExecution));
      expect(decision.targetModuleName, contains('Vision'));
    });

    test('Low confidence route triggers clarification question', () async {
      final mockClf = MockIntentClassifier(
        mockIntent: IntentCategory.documentReading,
        mockProb: 0.35,
        mockConfidence: 'LOW',
      );

      final router = AdaptiveRouter(classifier: mockClf);
      final decision = await router.routeQuery('Check this object paper');

      expect(decision.decisionType, equals(RoutingDecisionType.clarificationRequired));
      expect(decision.requiresClarification, isTrue);
      expect(decision.clarificationQuestion, isNotNull);
    });
  });
}
