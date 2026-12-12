import 'dart:convert';
import 'dart:math';
import 'package:flutter/services.dart' show rootBundle;
import '../../core/constants/app_constants.dart';
import 'intent_classifier_interface.dart';

class OnDeviceIntentClassifier implements IntentClassifier {
  Map<String, int> _vocab = {};
  List<double> _idf = [];
  List<String> _classes = [];
  List<List<double>> _coefs = [];
  List<double> _intercepts = [];
  double _highThreshold = AppConstants.highConfidenceThreshold;
  double _lowThreshold = AppConstants.lowConfidenceThreshold;
  bool _isInitialized = false;

  @override
  Future<void> initialize() async {
    if (_isInitialized) return;

    try {
      final String jsonStr = await rootBundle.loadString('assets/models/intent_model.json');
      final Map<String, dynamic> data = json.decode(jsonStr);

      _vocab = Map<String, int>.from(data['vocabulary']);
      _idf = List<double>.from(data['idf']);
      _classes = List<String>.from(data['classes']);
      _intercepts = List<double>.from(data['intercepts']);
      _highThreshold = (data['thresholds']['high'] as num).toDouble();
      _lowThreshold = (data['thresholds']['low'] as num).toDouble();

      final List coefsRaw = data['coefficients'];
      _coefs = coefsRaw.map((row) => List<double>.from(row)).toList();

      _isInitialized = true;
    } catch (e) {
      print('Error initializing on-device intent classifier: $e');
      _isInitialized = false;
    }
  }

  /// Tokenizes text into unigrams and bigrams matching sklearn's `(?u)\b\w+\b`
  List<String> _tokenize(String text) {
    final words = RegExp(r'[a-z0-9_]+')
        .allMatches(text.toLowerCase())
        .map((m) => m.group(0)!)
        .where((w) => w.isNotEmpty)
        .toList();
    final List<String> nGrams = List.from(words);

    for (int i = 0; i < words.length - 1; i++) {
      nGrams.add('${words[i]} ${words[i + 1]}');
    }
    return nGrams;
  }

  /// Transforms text to TF-IDF feature vector matching trained model vocabulary
  List<double> _transform(String text) {
    final nGrams = _tokenize(text);
    final termCounts = <String, int>{};
    for (final term in nGrams) {
      termCounts[term] = (termCounts[term] ?? 0) + 1;
    }

    final int numFeatures = _idf.length;
    final List<double> tfidfVec = List.filled(numFeatures, 0.0);
    final double docLength = nGrams.length.toDouble();

    if (docLength == 0) return tfidfVec;

    termCounts.forEach((term, count) {
      final index = _vocab[term];
      if (index != null && index < numFeatures) {
        final tf = count / docLength;
        tfidfVec[index] = tf * _idf[index];
      }
    });

    // L2 Normalization
    double norm = 0.0;
    for (final val in tfidfVec) {
      norm += val * val;
    }
    if (norm > 0) {
      norm = sqrt(norm);
      for (int i = 0; i < numFeatures; i++) {
        tfidfVec[i] /= norm;
      }
    }

    return tfidfVec;
  }

  IntentCategory _mapLabelToCategory(String label) {
    switch (label) {
      case 'SCENE_DESCRIPTION': return IntentCategory.sceneDescription;
      case 'OBJECT_IDENTIFICATION': return IntentCategory.objectIdentification;
      case 'DOCUMENT_READING': return IntentCategory.documentReading;
      case 'MEDICINE_READING': return IntentCategory.medicineReading;
      case 'FOOD_LABEL_READING': return IntentCategory.foodLabelReading;
      case 'BILL_READING': return IntentCategory.billReading;
      case 'MEMORY_STORE': return IntentCategory.memoryStore;
      case 'MEMORY_RETRIEVE': return IntentCategory.memoryRetrieve;
      case 'EXPIRY_QUERY': return IntentCategory.expiryQuery;
      case 'HAZARD_QUERY': return IntentCategory.hazardQuery;
      case 'CHANGE_DETECTION': return IntentCategory.changeDetection;
      case 'TASK_ASSISTANCE': return IntentCategory.taskAssistance;
      case 'ROUTINE_QUERY': return IntentCategory.routineQuery;
      case 'GENERAL_QUERY': return IntentCategory.generalQuery;
      case 'APP_CONTROL': return IntentCategory.appControl;
      case 'PRIVACY_REQUEST': return IntentCategory.privacyRequest;
      default: return IntentCategory.unknown;
    }
  }

  @override
  Future<IntentResult> classify(String userQuery) async {
    if (!_isInitialized) await initialize();

    final featureVec = _transform(userQuery);
    final int numClasses = _classes.length;
    final List<double> logits = List.filled(numClasses, 0.0);

    for (int c = 0; c < numClasses; c++) {
      double score = _intercepts[c];
      final coefRow = _coefs[c];
      for (int i = 0; i < featureVec.length; i++) {
        score += featureVec[i] * coefRow[i];
      }
      logits[c] = score;
    }

    // Softmax probabilities
    final double maxLogit = logits.reduce(max);
    final List<double> expScores = logits.map((l) => exp(l - maxLogit)).toList();
    final double sumExp = expScores.reduce((a, b) => a + b);
    final List<double> probs = expScores.map((e) => e / sumExp).toList();

    int maxIdx = 0;
    double maxProb = probs[0];
    for (int i = 1; i < numClasses; i++) {
      if (probs[i] > maxProb) {
        maxProb = probs[i];
        maxIdx = i;
      }
    }

    String rawLabel = _classes[maxIdx];
    final qClean = userQuery.toLowerCase().replaceAll(RegExp(r'[^\w\s]'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();

    final isHowToGeneral = RegExp(
      r'^(?:how do i|how does|how can i|explain|tell me how|what features|what commands|what can you do|what can you help|what can you assist|what can omnisense|what tasks|list available|list the voice|help$)',
    ).hasMatch(qClean);
    final isTaskOrRoutine = RegExp(
      r'\b(?:help me find|help me locate|help me scan|help me check|help me align|help me navigate|guide me|start task|start a guided|start guided|walk me through|assist me|next step|continue task|continue the guided|i found it|step by step)\b',
    ).hasMatch(qClean) ||
        qClean.contains('routine');

    // 0. General "how-to / capabilities" and repeat/app-control commands
    if (RegExp(
      r'^(?:repeat(?: that)?|say that again|what did you say|pardon|come again|stop speaking|stop audio|speak slower|speak faster|slower|faster|volume up|louder|check for updates?|update(?: the)? app|is there an? (?:app )?update|latest version)$',
    ).hasMatch(qClean)) {
      rawLabel = 'APP_CONTROL';
      maxProb = max(maxProb, 0.92);
    } else if (isHowToGeneral) {
      rawLabel = 'GENERAL_QUERY';
      maxProb = max(maxProb, 0.90);
    }
    // 1. Privacy / clear / delete all data requests
    else if (qClean.contains('clear my saved') ||
        qClean.contains('delete all') ||
        qClean.contains('wipe') ||
        qClean.contains('erase my') ||
        qClean.contains('erase all') ||
        qClean.contains('erase everything') ||
        qClean.contains('forget everything') ||
        qClean.contains('forget all') ||
        qClean.contains('purge all') ||
        qClean.contains('clear all memory') ||
        qClean.contains('clear visual memory') ||
        qClean.contains('clear all saved') ||
        qClean.contains('clear all private') ||
        qClean.contains('clear private') ||
        qClean.contains('clear database') ||
        qClean.contains('reset visual memory') ||
        qClean.contains('reset my private') ||
        qClean.contains('delete stored medicine') ||
        qClean.contains('delete everything from') ||
        qClean.contains('remove all remembered') ||
        qClean.contains('remove my personal memory')) {
      rawLabel = 'PRIVACY_REQUEST';
      maxProb = max(maxProb, 0.92);
    }
    // 2. Explicit baseline save/update/reset & change-detection queries (before MEMORY_STORE "save this")
    else if (qClean.contains('baseline') ||
        qClean.contains('what changed') ||
        qClean.contains('what change') ||
        qClean.contains('since earlier') ||
        qClean.contains('still in place') ||
        qClean.contains('different on') ||
        qClean.contains('compare current view') ||
        qClean.contains('compare with')) {
      rawLabel = 'CHANGE_DETECTION';
      maxProb = max(maxProb, 0.88);
    }
    // 3. Multi-step Task Assistance & Daily Routine queries (don't hijack into single-turn reading/expiry)
    else if (isTaskOrRoutine && !qClean.contains('cancel') && !qClean.contains('stop task')) {
      if (qClean.contains('routine') ||
          qClean.contains('morning') ||
          qClean.contains('daily') ||
          qClean.contains('evening') ||
          qClean.contains('sweep')) {
        rawLabel = 'ROUTINE_QUERY';
      } else {
        rawLabel = 'TASK_ASSISTANCE';
      }
      maxProb = max(maxProb, 0.88);
    }
    // 4. Medical expiry registration, update, deletion & retrieval
    else if (qClean.contains('expire') ||
        qClean.contains('expires') ||
        qClean.contains('expired') ||
        qClean.contains('expiring') ||
        qClean.contains('expiry') ||
        qClean.contains('expiration') ||
        qClean.contains('best before') ||
        qClean.contains('use by')) {
      rawLabel = 'EXPIRY_QUERY';
      maxProb = max(maxProb, 0.90);
    } else if (qClean.contains('remember this medicine') ||
        qClean.contains('track this medicine') ||
        qClean.contains('register this medicine') ||
        qClean.contains('medicine i registered') ||
        qClean.contains('registered medicine') ||
        qClean.contains('delete medicine') ||
        qClean.contains('remove medicine') ||
        RegExp(r'\b(?:track|register|remember|save|update|delete|remove|check)\s+(?:my\s+|the\s+)?[a-z0-9\s]+?(?:\s+expiry|\s+medicine)$').hasMatch(qClean) ||
        ((qClean.contains('paracetamol') ||
                qClean.contains('ibuprofen') ||
                qClean.contains('aspirin') ||
                qClean.contains('amoxicillin') ||
                qClean.contains('insulin') ||
                qClean.contains('medicine')) &&
            (qClean.contains('track') ||
                qClean.contains('register') ||
                qClean.contains('registered') ||
                qClean.contains('saved') ||
                qClean.contains('did i save') ||
                qClean.contains('delete') ||
                qClean.contains('remove') ||
                qClean.contains('remember my') ||
                qClean.contains('remember this')))) {
      rawLabel = 'EXPIRY_QUERY';
      maxProb = max(maxProb, 0.90);
    }
    // 5. Memory Retrieval BEFORE Memory Store
    else if (((qClean.contains('what items did i') ||
                qClean.contains('what did i ask you to remember') ||
                qClean.contains('what did i save') ||
                qClean.contains('list saved') ||
                qClean.contains('list all saved') ||
                qClean.contains('do you remember where') ||
                qClean.contains('can you remember where') ||
                qClean.contains('remember where my') ||
                qClean.contains('where did i keep') ||
                qClean.contains('where did i put') ||
                qClean.contains('where did i leave') ||
                qClean.contains('where did i place') ||
                qClean.contains('where was my') ||
                qClean.contains('where were my') ||
                qClean.contains('last location of') ||
                qClean.contains('last recorded') ||
                qClean.contains('where are my') ||
                qClean.contains('where are the') ||
                qClean.contains('where is my') ||
                qClean.contains('where is the') ||
                qClean.contains('where s my') ||
                qClean.contains('tell me where') ||
                qClean.contains('can you find my') ||
                qClean.contains('have you seen my') ||
                qClean.contains('remind me where')) &&
            !qClean.startsWith('remember where')) ||
        RegExp(r'\b(?:find|look up|check|retrieve)\b.+\b(?:memory|saved)\b').hasMatch(qClean) ||
        RegExp(r'\bwhere\s+(?:my|the)\s+.+?\s+(?:is|are|was|were)\b').hasMatch(qClean)) {
      rawLabel = 'MEMORY_RETRIEVE';
      maxProb = max(maxProb, 0.90);
    }
    // 6. Memory Storage, Location Updates & Per-Item Deletion
    else if ((RegExp(r'\b(?:forget|delete|remove)\s+(?:my\s+|the\s+)?.+').hasMatch(qClean) &&
            (qClean.contains('memory') ||
                RegExp(r'^(?:forget|delete|remove)\s+(?:my\s+)?[a-z0-9\s]+$').hasMatch(qClean))) ||
        qClean.contains('remember') ||
        qClean.contains('save this') ||
        qClean.contains('store this') ||
        qClean.contains('keep track of') ||
        RegExp(r'\b(?:save|store)\s+(?:my\s+|the\s+)?.+?\s+(?:on|at|in|near|under|by|inside)\s+').hasMatch(qClean) ||
        RegExp(r'\b(?:i\s+)?(?:moved|shifted|kept|put|placed|left)\s+(?:my\s+|the\s+).+?\s+(?:to|into|onto|on|at|in|near|under|by|inside)\s+').hasMatch(qClean)) {
      rawLabel = 'MEMORY_STORE';
      maxProb = max(maxProb, 0.90);
    }
    // 7. Medicine Identification
    else if (qClean.contains('what medicine') ||
        qClean.contains('what is this medicine') ||
        qClean.contains('identify this medicine') ||
        qClean.contains('paracetamol') ||
        qClean.contains('ibuprofen') ||
        qClean.contains('pill') ||
        qClean.contains('tablet') ||
        qClean.contains('capsule') ||
        qClean.contains('prescription')) {
      rawLabel = 'MEDICINE_READING';
      maxProb = max(maxProb, 0.88);
    }
    // 8. Text / OCR Reading
    else if (qClean.contains('read the text') ||
        qClean.contains('read text') ||
        qClean.contains('read this') ||
        qClean == 'read it' ||
        qClean == 'can you read this' ||
        qClean.contains('what does this say') ||
        qClean.contains('what does it say') ||
        qClean.contains('what is written')) {
      rawLabel = (qClean.contains('bill') || qClean.contains('receipt')) ? 'BILL_READING' : 'DOCUMENT_READING';
      maxProb = max(maxProb, 0.88);
    }
    // 9. Explicit Scene Description & Short Everyday Visual Questions
    else if (qClean.contains('describe the scene') ||
        qClean.contains('describe the surroundings') ||
        qClean.contains('describe surroundings') ||
        qClean == 'describe this' ||
        qClean.contains('describe what') ||
        qClean.contains('tell me what you see') ||
        qClean.contains('tell me what s in front') ||
        qClean.contains('what can you see') ||
        qClean.contains('what do you see') ||
        qClean.contains('what is in front of me') ||
        qClean.contains('what s in front') ||
        qClean.contains('whats in front') ||
        qClean.contains('what is around me') ||
        qClean.contains('what s around') ||
        qClean.contains('whats around') ||
        qClean.contains('look around') ||
        qClean.contains('scan the room') ||
        qClean.contains('tell me about the objects') ||
        qClean.contains('describe the objects') ||
        qClean.contains('describe objects') ||
        qClean == 'what is this' ||
        qClean == 'whats this' ||
        qClean == 'what s this' ||
        qClean == 'what is that' ||
        qClean == 'whats that' ||
        qClean == 'what s that' ||
        qClean == 'what am i pointing at' ||
        qClean == 'what am i looking at' ||
        qClean == 'what am i holding' ||
        qClean.contains('what color') ||
        qClean.contains('what colour') ||
        qClean.contains('is the light on') ||
        qClean.contains('lights on') ||
        qClean.contains('is it dark') ||
        qClean.contains('is it bright') ||
        qClean.contains('check lighting') ||
        qClean.contains('how bright')) {
      rawLabel = 'SCENE_DESCRIPTION';
      maxProb = max(maxProb, 0.90);
    }
    // 10. Short Object Identification & Hazard Questions
    else if (qClean == 'what object is this' ||
        qClean == 'what item is this' ||
        qClean == 'identify this object' ||
        qClean == 'identify this' ||
        qClean == 'what thing is this' ||
        qClean.startsWith('is there a ') ||
        qClean.startsWith('is there an ') ||
        qClean.startsWith('are there any ') ||
        qClean.startsWith('do you see a ') ||
        qClean.startsWith('do you see an ') ||
        qClean.startsWith('can you see a ') ||
        qClean.startsWith('how many ')) {
      rawLabel = 'OBJECT_IDENTIFICATION';
      maxProb = max(maxProb, 0.88);
    } else if (qClean.contains('blocking me') ||
        qClean.contains('in my way') ||
        qClean.contains('safe to walk') ||
        qClean.contains('bump into')) {
      rawLabel = 'HAZARD_QUERY';
      maxProb = max(maxProb, 0.88);
    }
    // 11. Change Detection fallback for low-margin SCENE_DESCRIPTION
    else if (rawLabel == 'SCENE_DESCRIPTION' &&
        maxProb < 0.85 &&
        (qClean.contains('changed') ||
            qClean.contains('since earlier') ||
            qClean.contains('still in place') ||
            qClean.contains('baseline'))) {
      rawLabel = 'CHANGE_DETECTION';
      maxProb = max(maxProb, 0.84);
    }
    final category = _mapLabelToCategory(rawLabel);

    String confidenceLevel = 'LOW';
    if (maxProb >= _highThreshold) {
      confidenceLevel = 'HIGH';
    } else if (maxProb >= _lowThreshold) {
      confidenceLevel = 'MEDIUM';
    }

    return IntentResult(
      intent: category,
      rawIntentLabel: rawLabel,
      probability: maxProb,
      confidenceLevel: confidenceLevel,
    );
  }
}
