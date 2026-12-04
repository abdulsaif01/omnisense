import '../../ml/document_classifier/document_classifier_interface.dart';
import '../expiry/expiry_intelligence_engine.dart';

class StructuredDocumentResult {
  final DocumentCategory category;
  final String title;
  final Map<String, String> extractedFields;
  final String summarySpeech;
  final String? extractedExpiryDate;
  final String? detectedItemName;

  const StructuredDocumentResult({
    required this.category,
    required this.title,
    required this.extractedFields,
    required this.summarySpeech,
    this.extractedExpiryDate,
    this.detectedItemName,
  });
}

class OCRDocumentEngine implements DocumentClassifier {
  static final RegExp _expiryRegex = RegExp(
    r'(?:exp(?:iry|ires)?(?:\s*date|\s*end)?|best\s*before|use\s*(?:by|before)|valid\s*thru|bb)[:.\s]*'
    r'([0-9]{4}[-/.][0-9]{1,2}[-/.][0-9]{1,2}'
    r'|[0-9]{1,2}[-/.][0-9]{1,2}[-/.][0-9]{2,4}'
    r'|[0-9]{1,2}[-\s]+[A-Za-z]{3,9}[-\s]+(?:20)?[0-9]{2}'
    r'|[0-9]{1,2}[-/.][0-9]{2,4}'
    r'|[0-9]{4}[-/.][0-9]{1,2}'
    r'|[A-Za-z]{3,9}\s+[0-9]{1,2}(?:st|nd|rd|th)?(?:\s*,?\s*20[0-9]{2})?'
    r'|[A-Za-z]{3,9}\s+20[0-9]{2})',
    caseSensitive: false,
  );

  static String? _extractValidatedExpiry(String rawText) {
    for (final m in _expiryRegex.allMatches(rawText)) {
      final cand = m.group(1)?.trim() ?? '';
      final parsed = ExpiryIntelligenceEngine.parseExpiryDate(cand);
      if (parsed != null) {
        return ExpiryIntelligenceEngine.formatIsoDate(parsed);
      }
    }
    return null;
  }

  static final RegExp _boilerplateLineRegex = RegExp(
    r'^(?:exp|expiry|best\s*before|use\s*(?:by|before)|bb|date|rx\s*#|mfg|lot|batch|'
    r'nutrition\s*facts|ingredients\b|keep\s+out\s+of\s+reach|directions|warnings?|'
    r'thank\s+you|welcome|tax\s*invoice|cash\s*receipt|tel:|phone:|gst)',
    caseSensitive: false,
  );

  static String _pickMeaningfulTitle(
    List<String> lines, {
    String fallback = 'Scanned Product',
    DocumentCategory category = DocumentCategory.generalDocument,
  }) {
    if (category == DocumentCategory.medicine) {
      for (final line in lines) {
        final cleaned = line.trim();
        if (_boilerplateLineRegex.hasMatch(cleaned)) continue;
        if (RegExp(r'\b\d+\s*(?:mg|ml|mcg|g)\b', caseSensitive: false).hasMatch(cleaned) &&
            RegExp(r'[A-Za-z]{3,}').hasMatch(cleaned)) {
          return cleaned;
        }
      }
    }
    for (final line in lines) {
      final cleaned = line.trim();
      final alphaCount = RegExp(r'[A-Za-z]').allMatches(cleaned).length;
      if (alphaCount >= 3 && !_boilerplateLineRegex.hasMatch(cleaned)) {
        return cleaned;
      }
    }
    for (final line in lines) {
      final cleaned = line.trim();
      if (RegExp(r'[A-Za-z]').allMatches(cleaned).length >= 3) {
        return cleaned;
      }
    }
    return fallback;
  }

  static ({DocumentCategory category, double confidence}) _detectCategory(String rawOcrText) {
    final textLower = rawOcrText.toLowerCase();

    int medScore = 0;
    for (final kw in const [
      'paracetamol', 'ibuprofen', 'aspirin', 'amoxicillin', 'insulin',
      'tablet', 'capsule', 'dosage', 'prescription', 'pharma', 'syrup', 'drops', 'ointment',
    ]) {
      if (textLower.contains(kw)) medScore += 2;
    }
    if (RegExp(r'\b\d+\s*(?:mg|ml|mcg)\b').hasMatch(textLower)) medScore += 2;
    if (RegExp(r'\brx\s*#?').hasMatch(textLower)) medScore += 2;
    if (RegExp(r'\b(?:exp|expiry|expiration)\b').hasMatch(textLower)) medScore += 1;

    int billScore = 0;
    for (final kw in const [
      'receipt', 'invoice', 'subtotal', 'grand total', 'amount due', 'balance due',
      'vendor', 'cashier', 'paid via', 'visa', 'mastercard', 'tax', 'gst', 'change',
    ]) {
      if (textLower.contains(kw)) billScore += 2;
    }
    if (RegExp(r'\btotal(?:\s+amount)?\b').hasMatch(textLower)) billScore += 2;
    if (RegExp(r'[\$₹€£]\s*[0-9]+(?:\.[0-9]{2})?').hasMatch(textLower)) billScore += 1;

    int foodScore = 0;
    for (final kw in const [
      'ingredients', 'calories', 'nutrition', 'allergens', 'net wt', 'serving size',
      'best before', 'use by', 'gluten', 'carbohydrate', 'protein', 'sodium', 'cereal', 'yogurt',
    ]) {
      if (textLower.contains(kw)) foodScore += 2;
    }

    if (billScore >= medScore && billScore >= foodScore && billScore >= 2) {
      return (category: DocumentCategory.billReceipt, confidence: billScore >= 4 ? 0.94 : 0.86);
    }
    if (foodScore > medScore && foodScore >= 2) {
      return (category: DocumentCategory.foodLabel, confidence: foodScore >= 4 ? 0.93 : 0.85);
    }
    if (medScore >= 2) {
      return (category: DocumentCategory.medicine, confidence: medScore >= 4 ? 0.94 : 0.86);
    }
    return (category: DocumentCategory.generalDocument, confidence: 0.80);
  }

  @override
  Future<DocumentClassificationResult> classifyDocument(String rawOcrText) async {
    final detected = _detectCategory(rawOcrText);
    final fields = extractStructuredFields(rawOcrText, detected.category);

    return DocumentClassificationResult(
      category: detected.category,
      confidence: detected.confidence,
      extractedFields: fields,
    );
  }

  Map<String, String> extractStructuredFields(String rawText, DocumentCategory category) {
    final fields = <String, String>{};
    final lines = rawText.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
    final expiryMatch = _expiryRegex.firstMatch(rawText);
    final validExpiryRaw = (expiryMatch != null && ExpiryIntelligenceEngine.parseExpiryDate(expiryMatch.group(1)!) != null)
        ? expiryMatch.group(1)!.trim()
        : null;

    if (category == DocumentCategory.medicine) {
      fields['Medicine Name'] = _pickMeaningfulTitle(lines, fallback: 'Unknown Medicine', category: category);

      final dosageMatch = RegExp(r'(\d+\s*(mg|ml|mcg|g))\b', caseSensitive: false).firstMatch(rawText);
      if (dosageMatch != null) fields['Dosage/Strength'] = dosageMatch.group(1)!;

      final dirLine = lines.where((l) => RegExp(r'\b(?:take|apply|use|every|daily|twice|once)\b', caseSensitive: false).hasMatch(l)).firstOrNull;
      if (dirLine != null) fields['Directions'] = dirLine;

      if (validExpiryRaw != null) {
        fields['Expiry Date'] = validExpiryRaw;
      }
    } else if (category == DocumentCategory.billReceipt) {
      fields['Vendor'] = _pickMeaningfulTitle(lines, fallback: 'Vendor Store', category: category);

      final totalMatch = RegExp(
        r'(?:grand\s+total|total\s+amount|amount\s+due|balance\s+due|total)[:\s]*([\$₹€£]|Rs\.?)?\s*([0-9][0-9,]*\.[0-9]{2})',
        caseSensitive: false,
      ).firstMatch(rawText);
      if (totalMatch != null) {
        final sym = totalMatch.group(1) ?? '\$';
        fields['Total Amount'] = '$sym${totalMatch.group(2)}';
      }

      final taxMatch = RegExp(r'(?:tax|gst|vat)(?:\s+amount)?[:\s]*([\$₹€£]|Rs\.?)?\s*([0-9][0-9,]*\.[0-9]{2})', caseSensitive: false).firstMatch(rawText);
      if (taxMatch != null) {
        final sym = taxMatch.group(1) ?? '\$';
        fields['Tax'] = '$sym${taxMatch.group(2)}';
      }
    } else if (category == DocumentCategory.foodLabel) {
      fields['Product Name'] = _pickMeaningfulTitle(lines, fallback: 'Food Product', category: category);
      if (validExpiryRaw != null) {
        fields['Expiry Date'] = validExpiryRaw;
      }

      final calMatch = RegExp(r'calories[:\s]*(\d+)', caseSensitive: false).firstMatch(rawText);
      if (calMatch != null) fields['Calories'] = calMatch.group(1)!;

      final lower = rawText.toLowerCase();
      final allergens = [
        for (final a in const ['peanut', 'tree nut', 'nuts', 'milk', 'dairy', 'soy', 'gluten', 'wheat', 'egg', 'shellfish', 'sesame'])
          if (lower.contains(a)) a,
      ];
      if (allergens.isNotEmpty) {
        fields['Allergen Warning'] = 'Contains ${allergens.join(', ')} (check label details)';
      }
    }

    return fields;
  }

  StructuredDocumentResult processDocument(String rawOcrText) {
    if (rawOcrText.trim().isEmpty) {
      return const StructuredDocumentResult(
        category: DocumentCategory.generalDocument,
        title: 'No Text Detected',
        extractedFields: {},
        summarySpeech: 'No readable text was detected in the current image.',
      );
    }

    final detected = _detectCategory(rawOcrText);
    final category = detected.category;
    final lines = rawOcrText.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
    final cleanSummary = lines.take(4).join(' ');
    final titleLine = _pickMeaningfulTitle(lines, category: category);
    final extractedExpiry = _extractValidatedExpiry(rawOcrText);
    final fields = extractStructuredFields(rawOcrText, category);

    if (category == DocumentCategory.medicine) {
      final medName = fields['Medicine Name'] ?? titleLine;
      final extraParts = <String>[
        if (fields['Dosage/Strength'] != null) 'Dosage ${fields['Dosage/Strength']}',
        if (fields['Directions'] != null) fields['Directions']!,
        if (extractedExpiry != null) 'Expiry date $extractedExpiry',
      ];
      final detail = extraParts.isNotEmpty ? '${extraParts.join('. ')}.' : cleanSummary;
      return StructuredDocumentResult(
        category: DocumentCategory.medicine,
        title: 'Medicine Packaging Text',
        extractedFields: fields,
        extractedExpiryDate: extractedExpiry,
        detectedItemName: medName,
        summarySpeech: 'Medicine packaging read: $medName. $detail',
      );
    } else if (category == DocumentCategory.billReceipt) {
      final vendor = fields['Vendor'] ?? titleLine;
      final totalStr = fields['Total Amount'] != null ? 'Total amount: ${fields['Total Amount']}. ' : '';
      final taxStr = fields['Tax'] != null ? 'Tax: ${fields['Tax']}. ' : '';
      return StructuredDocumentResult(
        category: DocumentCategory.billReceipt,
        title: 'Receipt Text',
        extractedFields: fields,
        detectedItemName: vendor,
        summarySpeech: 'Receipt from $vendor. $totalStr${taxStr}Details: $cleanSummary',
      );
    } else if (category == DocumentCategory.foodLabel) {
      final prod = fields['Product Name'] ?? titleLine;
      final extraParts = <String>[
        if (fields['Calories'] != null) 'Calories: ${fields['Calories']}',
        if (fields['Allergen Warning'] != null) fields['Allergen Warning']!,
        if (extractedExpiry != null) 'Expiry date: $extractedExpiry',
      ];
      final extra = extraParts.isNotEmpty ? '${extraParts.join('. ')}. ' : '';
      return StructuredDocumentResult(
        category: DocumentCategory.foodLabel,
        title: 'Food Packaging Label',
        extractedFields: fields,
        extractedExpiryDate: extractedExpiry,
        detectedItemName: prod,
        summarySpeech: 'Food label for $prod. $extra$cleanSummary',
      );
    } else {
      return StructuredDocumentResult(
        category: DocumentCategory.generalDocument,
        title: 'Printed Document',
        extractedFields: {'Text Content': cleanSummary},
        extractedExpiryDate: extractedExpiry,
        detectedItemName: titleLine,
        summarySpeech: 'Document content read: $cleanSummary',
      );
    }
  }
}
