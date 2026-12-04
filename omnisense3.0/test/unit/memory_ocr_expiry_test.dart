import 'package:flutter_test/flutter_test.dart';
import 'package:omnisense/features/ocr/ocr_document_engine.dart';
import 'package:omnisense/features/memory/visual_memory_engine.dart';
import 'package:omnisense/features/expiry/expiry_intelligence_engine.dart';
import 'package:omnisense/ml/document_classifier/document_classifier_interface.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('OCR & Document Engine Tests', () {
    final ocrEngine = OCRDocumentEngine();

    test('Classifies medicine prescription document correctly', () async {
      const text = 'Paracetamol 500mg tablets. Take 1 tablet every 6 hours. Exp: 12/2027';
      final result = await ocrEngine.classifyDocument(text);

      expect(result.category, equals(DocumentCategory.medicine));
      expect(result.extractedFields['Dosage/Strength'], equals('500mg'));
      expect(result.extractedFields['Expiry Date'], equals('12/2027'));
    });

    test('Classifies bill receipt document correctly', () async {
      const text = 'Supermarket Store Receipt\nItem 1: \$12.00\nTotal Amount: \$34.50';
      final result = await ocrEngine.classifyDocument(text);

      expect(result.category, equals(DocumentCategory.billReceipt));
      expect(result.extractedFields['Total Amount'], equals('\$34.50'));
    });
  });

  group('Visual Memory Cosine Similarity Tests', () {
    test('Identical embedding vectors produce similarity 1.0', () {
      final vecA = [0.2, 0.4, 0.6, 0.8];
      final vecB = [0.2, 0.4, 0.6, 0.8];

      final sim = VisualMemoryEngine.calculateCosineSimilarity(vecA, vecB);
      expect(sim, closeTo(1.0, 0.001));
    });

    test('Orthogonal vectors produce similarity 0.0', () {
      final vecA = [1.0, 0.0];
      final vecB = [0.0, 1.0];

      final sim = VisualMemoryEngine.calculateCosineSimilarity(vecA, vecB);
      expect(sim, closeTo(0.0, 0.001));
    });
  });

  group('Expiry Intelligence Query Tests', () {
    test('Returns clear message when database has no matching expiry record', () async {
      final response = await ExpiryIntelligenceEngine.processExpiryQuery('When does milk expire?');
      expect(response, contains('No recorded expiry dates found'));
    });
  });
}
