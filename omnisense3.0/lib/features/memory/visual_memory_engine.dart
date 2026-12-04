import 'dart:convert';
import 'dart:math';
import 'package:flutter/foundation.dart';
import '../../core/constants/app_constants.dart';
import '../../data/database/local_database_helper.dart';
import '../../ml/object_detector/object_detector_interface.dart';
import '../vision/spatial_reasoning_engine.dart';

class VisualMemoryItem {
  final int? id;
  final String objectName;
  final String userDefinedName;
  final String locationContext;
  final String description;
  final String timestamp;
  final double confidence;
  final List<double> embedding;
  final List<Map<String, dynamic>> history;

  VisualMemoryItem({
    this.id,
    required this.objectName,
    required this.userDefinedName,
    required this.locationContext,
    this.description = '',
    required this.timestamp,
    required this.confidence,
    required this.embedding,
    this.history = const [],
  });

  Map<String, dynamic> toMap() => {
        'id': id,
        'objectName': objectName,
        'userDefinedName': userDefinedName,
        'locationContext': locationContext,
        'description': description,
        'timestamp': timestamp,
        'confidence': confidence,
        'embedding': embedding.join(','),
        'historyJson': json.encode(history),
      };

  factory VisualMemoryItem.fromMap(Map<String, dynamic> map) {
    final embStr = map['embedding'] as String? ?? '';
    final embList = embStr.isNotEmpty
        ? embStr.split(',').map((e) => double.tryParse(e) ?? 0.0).toList()
        : <double>[];

    List<Map<String, dynamic>> parsedHistory = const [];
    final histStr = map['historyJson'] as String? ?? '';
    if (histStr.isNotEmpty) {
      try {
        final raw = json.decode(histStr) as List;
        parsedHistory = raw.map((e) => Map<String, dynamic>.from(e as Map)).toList();
      } catch (_) {}
    }

    return VisualMemoryItem(
      id: map['id'] as int?,
      objectName: map['objectName'] as String,
      userDefinedName: map['userDefinedName'] as String,
      locationContext: (map['locationContext'] as String?) ?? 'in front of you',
      description: (map['description'] as String?) ?? '',
      timestamp: map['timestamp'] as String,
      confidence: (map['confidence'] as num).toDouble(),
      embedding: embList,
      history: parsedHistory,
    );
  }
}

class MemoryStoreOutcome {
  final bool saved;
  final bool needsClarification;
  final String pendingItem;
  final String responseText;
  final VisualMemoryItem? record;

  const MemoryStoreOutcome({
    required this.saved,
    required this.needsClarification,
    this.pendingItem = '',
    required this.responseText,
    this.record,
  });
}

class VisualMemoryEngine {
  static const double minDetectionConfidence = 0.45;

  static const Set<String> _retrievalStopWords = {
    'where', 'did', 'keep', 'kept', 'put', 'place', 'placed', 'leave', 'left',
    'find', 'was', 'were', 'are', 'is', 'the', 'my', 'last', 'seen', 'recorded',
    'location', 'what', 'items', 'ask', 'you', 'remember', 'have', 'saved',
    'memory', 'visual', 'can', 'could', 'tell', 'remind', 'previously', 'history',
    'does', 'do', 'been', 'any', 'all', 'please', 'give', 'show', 'about',
  };

  static String _normalizeToken(String token) {
    final t = token.toLowerCase().trim();
    if (t.length > 4 && (t.endsWith('shes') || t.endsWith('ches') || t.endsWith('xes') || t.endsWith('zes') || t.endsWith('sses'))) {
      return t.substring(0, t.length - 2);
    }
    if (t.length > 3 && t.endsWith('s') && !t.endsWith('ss')) {
      return t.substring(0, t.length - 1);
    }
    return t;
  }

  static String formatContextualTimestamp(String isoTimestamp, {DateTime? now}) {
    final dt = DateTime.tryParse(isoTimestamp);
    if (dt == null) return 'recently';
    final ref = now ?? DateTime.now();
    final refDate = DateTime(ref.year, ref.month, ref.day);
    final dtDate = DateTime(dt.year, dt.month, dt.day);
    final diffDays = refDate.difference(dtDate).inDays;

    final hour12 = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
    final minute = dt.minute.toString().padLeft(2, '0');
    final period = dt.hour >= 12 ? 'PM' : 'AM';
    final timeStr = '$hour12:$minute $period';

    if (diffDays == 0) return 'today at $timeStr';
    if (diffDays == 1) return 'yesterday at $timeStr';
    return 'on ${dt.month}/${dt.day} at $timeStr';
  }

  static Future<int> storeObjectMemory({
    required String objectName,
    required String userDefinedName,
    required String locationContext,
    required List<double> embedding,
    String description = '',
    double confidence = 0.92,
  }) async {
    final objClean = objectName.trim();
    final userClean = userDefinedName.trim();
    final locClean = locationContext.trim();
    final descClean = description.trim().isNotEmpty ? description.trim() : '$userClean at $locClean';
    final nowIso = DateTime.now().toIso8601String();
    final normTarget = _normalizeToken(userClean);

    try {
      final db = await LocalDatabaseHelper.instance;
      final existingAll = await listAllMemories();
      VisualMemoryItem? existing;
      for (final r in existingAll) {
        if (r.userDefinedName.toLowerCase() == userClean.toLowerCase() ||
            _normalizeToken(r.userDefinedName) == normTarget) {
          existing = r;
          break;
        }
      }

      if (existing != null && existing.id != null) {
        final updatedHistory = List<Map<String, dynamic>>.from(existing.history)
          ..add({
            'locationContext': existing.locationContext,
            'description': existing.description,
            'timestamp': existing.timestamp,
          });
        final trimmedHistory = updatedHistory.length > 10
            ? updatedHistory.sublist(updatedHistory.length - 10)
            : updatedHistory;

        final id = existing.id!;
        await db.update(
          'visual_memory',
          {
            'objectName': objClean,
            'userDefinedName': userClean,
            'locationContext': locClean,
            'description': descClean,
            'timestamp': nowIso,
            'confidence': confidence,
            'embedding': embedding.join(','),
            'historyJson': json.encode(trimmedHistory),
          },
          where: 'id = ?',
          whereArgs: [id],
        );
        debugPrint('[MEMORY] Updated memory record #$id: $userClean at $locClean');
        return id;
      }

      final item = VisualMemoryItem(
        objectName: objClean,
        userDefinedName: userClean,
        locationContext: locClean,
        description: descClean,
        timestamp: nowIso,
        confidence: confidence,
        embedding: embedding,
      );
      final id = await db.insert('visual_memory', item.toMap()..remove('id'));
      debugPrint('[MEMORY] Saving memory record #$id: $userClean at $locClean');
      return id;
    } catch (e) {
      debugPrint('[MEMORY ERROR] Database error saving memory: $e');
      return -1;
    }
  }

  static Future<MemoryStoreOutcome> storeFromQueryStructured(
    String query, {
    List<Detection> detections = const [],
    List<double> embedding = const [],
  }) async {
    final q = query.trim().replaceAll(RegExp(r'[.!?]+$'), '');

    // 0. Targeted deletion: "Forget my keys" / "Delete keys from memory"
    final delMatch = RegExp(
      r'^(?:forget|delete|remove)\s+(?:my\s+|the\s+)?([a-z0-9\s]+?)(?:\s+from\s+(?:visual\s+)?memory)?$',
      caseSensitive: false,
    ).firstMatch(q);
    if (delMatch != null) {
      final target = delMatch.group(1)!.trim();
      final delRes = await deleteMemoryByName(target);
      return MemoryStoreOutcome(
        saved: false,
        needsClarification: false,
        responseText: delRes.responseText,
      );
    }

    final confidentDetections = detections.where((d) => d.confidence >= minDetectionConfidence).toList();
    String itemName = '';
    String location = '';
    double confidence = 0.90;

    // 1. Explicit placement / move / update: "I kept my phone in the bedroom", "I moved my keys to the kitchen"
    final moveMatch = RegExp(
      r'(?:i\s+)?(?:moved|put|placed|shifted|kept|left)\s+(?:my\s+|the\s+)?([a-z0-9\s]+?)\s+(?:to|into|onto|on|at|in|near|under|by|inside)\s+(?:the\s+)?([a-z0-9\s]+)$',
      caseSensitive: false,
    ).firstMatch(q);

    if (moveMatch != null) {
      itemName = moveMatch.group(1)!.trim();
      location = moveMatch.group(2)!.trim();
    } else {
      // 2. "Remember that I kept my wallet on the table" / "Save my keys on the shelf"
      final locMatch = RegExp(
        r'(?:remember|save|store)\s+(?:that\s+)?(?:i\s+(?:kept|put|left|placed)\s+)?(?:my\s+|the\s+)?([a-z0-9\s]+?)\s+(?:(?:is|are|was|were)\s+)?(?:kept\s+|placed\s+|left\s+)?(?:on|at|in|into|onto|near|under|by|inside)\s+(?:the\s+)?([a-z0-9\s]+)$',
        caseSensitive: false,
      ).firstMatch(q);
      if (locMatch != null) {
        itemName = locMatch.group(1)!.trim();
        location = locMatch.group(2)!.trim();
      } else {
        // 3. "Remember where I kept my wallet" / "Remember my keys"
        final keptMatch = RegExp(
          r'(?:remember|save|store)\s+(?:where\s+i\s+(?:kept|put|left|placed)\s+)?(?:my\s+|the\s+)?([a-z0-9\s]+)$',
          caseSensitive: false,
        ).firstMatch(q);
        if (keptMatch != null) {
          var cand = keptMatch.group(1)!.trim();
          cand = cand.replaceFirst(RegExp(r'^(?:this|that|it|object|item|spot)\b', caseSensitive: false), '').trim();
          cand = cand.replaceAll(RegExp(r'\b(?:in\s+memory|in\s+visual\s+memory|for\s+me|right\s+now)\b', caseSensitive: false), '').trim();
          if (cand.isNotEmpty && !const {'this', 'that', 'it', 'item', 'object'}.contains(cand.toLowerCase())) {
            itemName = cand;
          }
        }

        final asMatch = RegExp(
          r'(?:remember|save|store)\s+(?:this|it|object|item)?(?:\s+[a-z]+)?\s+as\s+(?:my\s+)?([a-z0-9\s]+)$',
          caseSensitive: false,
        ).firstMatch(q);
        if (asMatch != null) {
          itemName = asMatch.group(1)!.trim();
        }
      }
    }

    // Strip repeated leading pronouns/articles (e.g. "that my keys" -> "keys")
    itemName = itemName.replaceFirst(RegExp(r'^(?:(?:that|the|my|this|a|an)\s+)+', caseSensitive: false), '').trim();

    if (confidentDetections.isNotEmpty) {
      Detection? matched;
      if (itemName.isNotEmpty) {
        for (final d in confidentDetections) {
          if (SpatialReasoningEngine.matchesQueryLabel(itemName, d.label) ||
              d.label.toLowerCase().contains(itemName.toLowerCase()) ||
              itemName.toLowerCase().contains(d.label.toLowerCase())) {
            matched = d;
            break;
          }
        }
      }
      if (matched == null && itemName.isNotEmpty && location.isEmpty) {
        final nearbyNames = confidentDetections.map((d) => d.label).toSet().take(3).join(', ');
        return MemoryStoreOutcome(
          saved: false,
          needsClarification: true,
          pendingItem: itemName,
          responseText:
              'I heard $itemName, and I see $nearbyNames in view, but I could not confirm where your $itemName is placed. Please tell me where you kept it.',
        );
      }
      final top = matched ?? confidentDetections.first;
      if (itemName.isEmpty) itemName = top.label;
      if (location.isEmpty) {
        final nearby = confidentDetections.where((d) => d != top).map((d) => d.label).toSet().take(2).toList();
        location = nearby.isNotEmpty
            ? '${top.boundingBox.spatialLocation} near ${nearby.join(", ")}'
            : top.boundingBox.spatialLocation;
      }
      confidence = top.confidence;
    } else if (itemName.isNotEmpty && location.isEmpty) {
      return MemoryStoreOutcome(
        saved: false,
        needsClarification: true,
        pendingItem: itemName,
        responseText:
            'I heard $itemName, but I could not see where it is placed. Please point the camera at it or tell me where you kept your $itemName.',
      );
    }

    if (itemName.isEmpty) {
      return const MemoryStoreOutcome(
        saved: false,
        needsClarification: true,
        responseText:
            'I could not clearly identify the item from the camera. Please tell me what this item is and where you placed it.',
      );
    }

    final finalLocation = location.isNotEmpty ? location : 'in front of you';
    final nearbyLabels = confidentDetections
        .map((d) => d.label)
        .where((l) => l.toLowerCase() != itemName.toLowerCase())
        .toSet()
        .take(3)
        .toList();
    final description = nearbyLabels.isNotEmpty
        ? '$itemName $finalLocation, near ${nearbyLabels.join(", ")}'
        : '$itemName $finalLocation';

    final savedId = await storeObjectMemory(
      objectName: itemName,
      userDefinedName: itemName,
      locationContext: finalLocation,
      description: description,
      confidence: confidence,
      embedding: embedding,
    );

    if (savedId <= 0) {
      return const MemoryStoreOutcome(
        saved: false,
        needsClarification: false,
        responseText: 'Unable to save to local database right now. Please try again.',
      );
    }

    return MemoryStoreOutcome(
      saved: true,
      needsClarification: false,
      responseText: 'Saved object to visual memory: $itemName at $finalLocation.',
      record: VisualMemoryItem(
        id: savedId,
        objectName: itemName,
        userDefinedName: itemName,
        locationContext: finalLocation,
        description: description,
        timestamp: DateTime.now().toIso8601String(),
        confidence: confidence,
        embedding: embedding,
      ),
    );
  }

  static Future<String> storeFromUserQuery(
    String query, {
    List<Detection> detections = const [],
    List<double> embedding = const [],
  }) async {
    final outcome = await storeFromQueryStructured(
      query,
      detections: detections,
      embedding: embedding,
    );
    return outcome.responseText;
  }

  static Future<List<VisualMemoryItem>> listAllMemories() async {
    try {
      final db = await LocalDatabaseHelper.instance;
      final records = await db.query('visual_memory', orderBy: 'timestamp DESC, id DESC');
      return records.map((r) => VisualMemoryItem.fromMap(r)).toList();
    } catch (e) {
      debugPrint('[MEMORY ERROR] Failed to list memories: $e');
      return [];
    }
  }

  static Future<String> retrieveObjectLocation(
    String query, {
    List<double> queryEmbedding = const [],
    DateTime? now,
  }) async {
    final queryLower = query.toLowerCase().trim();
    final items = await listAllMemories();

    if (items.isEmpty) {
      return 'I have not yet recorded any items in visual memory.';
    }

    if (queryLower.contains('list all') ||
        queryLower.contains('what did i save') ||
        queryLower.contains('what items did i') ||
        queryLower.contains('ask you to remember')) {
      final summary = items
          .take(5)
          .map((e) => '${e.userDefinedName} at ${e.locationContext} (${formatContextualTimestamp(e.timestamp, now: now)})')
          .join(', ');
      return 'Your remembered items are: $summary.';
    }

    final qTokens = RegExp(r'[a-z0-9]+')
        .allMatches(queryLower)
        .map((m) => _normalizeToken(m.group(0)!))
        .where((t) => t.length > 2 && !_retrievalStopWords.contains(t))
        .toSet();

    // Expand common memory synonyms for better recall
    const memSynonyms = <String, Set<String>>{
      'glass': {'spectacle', 'eyeglass'},
      'spectacle': {'glass', 'eyeglass'},
      'phone': {'smartphone', 'mobile', 'cell'},
      'smartphone': {'phone', 'mobile', 'cell'},
      'cell': {'phone', 'smartphone'},
      'cane': {'stick', 'walking'},
      'stick': {'cane', 'walking'},
      'couch': {'sofa'},
      'sofa': {'couch'},
      'mug': {'cup', 'tumbler'},
      'cup': {'mug', 'tumbler'},
      'purse': {'wallet', 'handbag'},
      'wallet': {'purse'},
    };
    final expandedQTokens = <String>{...qTokens};
    for (final t in qTokens) {
      final syns = memSynonyms[t];
      if (syns != null) expandedQTokens.addAll(syns);
    }

    VisualMemoryItem? matched;
    double bestScore = 0.0;
    for (final item in items) {
      final uLower = item.userDefinedName.toLowerCase();
      final oLower = item.objectName.toLowerCase();
      double score = 0.0;

      if (queryLower == uLower || queryLower == oLower) {
        score += 120.0;
      } else if (queryLower.contains(uLower) && uLower.length >= 3) {
        score += 70.0 + uLower.length;
      } else if (queryLower.contains(oLower) && oLower.length >= 3) {
        score += 50.0 + oLower.length;
      } else if (uLower.contains(queryLower) && queryLower.length >= 3) {
        score += 45.0;
      }

      final itemTokens = RegExp(r'[a-z0-9]+')
          .allMatches('$uLower $oLower')
          .map((m) => _normalizeToken(m.group(0)!))
          .where((t) => t.length > 2)
          .toSet();
      final overlap = expandedQTokens.intersection(itemTokens);
      if (overlap.isNotEmpty) {
        final unionCount = expandedQTokens.union(itemTokens).length;
        score += overlap.length * 20.0 + (unionCount > 0 ? (overlap.length / unionCount) * 15.0 : 0.0);
      }

      if (queryEmbedding.isNotEmpty && item.embedding.isNotEmpty) {
        final sim = calculateCosineSimilarity(queryEmbedding, item.embedding);
        if (sim >= AppConstants.personalObjectMatchThreshold) {
          score += sim * 25.0;
        }
      }

      if (score > bestScore) {
        bestScore = score;
        matched = item;
      }
    }

    if (matched != null) {
      final whenStr = formatContextualTimestamp(matched.timestamp, now: now);
      final label = matched.userDefinedName;
      final verb = (label.toLowerCase().endsWith('s') && !label.toLowerCase().endsWith('ss')) ? 'were' : 'was';
      var msg = 'Your $label $verb last recorded at ${matched.locationContext} $whenStr.';
      if (matched.history.isNotEmpty &&
          (queryLower.contains('history') || queryLower.contains('before') || queryLower.contains('previously'))) {
        final prev = matched.history.last;
        final prevWhen = formatContextualTimestamp(prev['timestamp']?.toString() ?? '', now: now);
        msg += ' Previously it was at ${prev['locationContext']} $prevWhen.';
      }
      return msg;
    }

    if (queryEmbedding.isNotEmpty) {
      VisualMemoryItem? bestItem;
      double bestSim = -1.0;
      for (final item in items) {
        final sim = calculateCosineSimilarity(queryEmbedding, item.embedding);
        if (sim > bestSim) {
          bestSim = sim;
          bestItem = item;
        }
      }
      if (bestItem != null && bestSim >= AppConstants.personalObjectMatchThreshold) {
        final whenStr = formatContextualTimestamp(bestItem.timestamp, now: now);
        return 'Based on visual similarity (${bestSim.toStringAsFixed(2)}), your ${bestItem.userDefinedName} was last recorded at ${bestItem.locationContext} $whenStr.';
      }
    }

    if (qTokens.isNotEmpty) {
      return 'I have not recorded any location for your ${qTokens.join(" ")} yet.';
    }
    return 'I could not find a record for "$query" in visual memory.';
  }

  static Future<({bool deleted, String responseText})> deleteMemoryByName(String itemQuery) async {
    try {
      final targetNorm = _normalizeToken(itemQuery);
      final items = await listAllMemories();
      final db = await LocalDatabaseHelper.instance;
      for (final item in items) {
        if (item.userDefinedName.toLowerCase() == itemQuery.toLowerCase().trim() ||
            _normalizeToken(item.userDefinedName) == targetNorm ||
            _normalizeToken(item.objectName) == targetNorm ||
            item.userDefinedName.toLowerCase().contains(itemQuery.toLowerCase().trim())) {
          if (item.id != null) {
            await db.delete('visual_memory', where: 'id = ?', whereArgs: [item.id]);
            return (deleted: true, responseText: 'Removed ${item.userDefinedName} from visual memory.');
          }
        }
      }
      return (deleted: false, responseText: 'No visual memory record found for $itemQuery.');
    } catch (e) {
      debugPrint('[MEMORY ERROR] Failed to delete memory: $e');
      return (deleted: false, responseText: 'Failed to remove $itemQuery from visual memory.');
    }
  }

  static Future<int> clearAllMemories() async {
    try {
      final db = await LocalDatabaseHelper.instance;
      return await db.delete('visual_memory');
    } catch (e) {
      debugPrint('[MEMORY ERROR] Failed to clear memories: $e');
      return 0;
    }
  }

  static double calculateCosineSimilarity(List<double> vecA, List<double> vecB) {
    if (vecA.isEmpty || vecB.isEmpty || vecA.length != vecB.length) return 0.0;

    double dot = 0.0;
    double normA = 0.0;
    double normB = 0.0;

    for (int i = 0; i < vecA.length; i++) {
      dot += vecA[i] * vecB[i];
      normA += vecA[i] * vecA[i];
      normB += vecB[i] * vecB[i];
    }

    if (normA == 0.0 || normB == 0.0) return 0.0;
    return dot / (sqrt(normA) * sqrt(normB));
  }
}
