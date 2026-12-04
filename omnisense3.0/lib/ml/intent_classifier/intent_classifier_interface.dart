import '../../core/constants/app_constants.dart';

class IntentResult {
  final IntentCategory intent;
  final String rawIntentLabel;
  final double probability;
  final String confidenceLevel; // HIGH, MEDIUM, LOW

  const IntentResult({
    required this.intent,
    required this.rawIntentLabel,
    required this.probability,
    required this.confidenceLevel,
  });

  Map<String, dynamic> toJson() => {
        'intent': rawIntentLabel,
        'probability': probability,
        'confidence': confidenceLevel,
      };
}

abstract class IntentClassifier {
  Future<void> initialize();
  Future<IntentResult> classify(String userQuery);
}
