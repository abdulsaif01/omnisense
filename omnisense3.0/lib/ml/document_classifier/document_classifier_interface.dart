enum DocumentCategory {
  medicine,
  billReceipt,
  foodLabel,
  generalDocument,
  unknown
}

class DocumentClassificationResult {
  final DocumentCategory category;
  final double confidence;
  final Map<String, String> extractedFields;

  const DocumentClassificationResult({
    required this.category,
    required this.confidence,
    required this.extractedFields,
  });
}

abstract class DocumentClassifier {
  Future<DocumentClassificationResult> classifyDocument(String rawOcrText);
}
