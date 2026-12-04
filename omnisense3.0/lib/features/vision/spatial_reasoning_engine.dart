import '../../ml/object_detector/object_detector_interface.dart';

class SpatialReasoningEngine {
  static const Map<String, List<String>> _labelSynonyms = {
    'cell phone': ['phone', 'smartphone', 'mobile', 'mobile phone', 'iphone', 'android'],
    'cup': ['mug', 'coffee mug', 'coffee cup', 'tea cup', 'tumbler'],
    'wine glass': ['glass', 'water glass'],
    'couch': ['sofa', 'settee'],
    'dining table': ['table', 'desk', 'study table', 'work desk'],
    'handbag': ['bag', 'purse', 'tote'],
    'backpack': ['bag', 'rucksack', 'school bag', 'pack'],
    'laptop': ['computer', 'notebook', 'macbook'],
    'tv': ['television', 'monitor', 'screen'],
    'refrigerator': ['fridge', 'freezer'],
    'potted plant': ['plant', 'flowerpot'],
    'bottle': ['water bottle', 'flask'],
    'remote': ['remote control', 'tv remote'],
    'person': ['people', 'someone', 'anyone', 'man', 'woman', 'human'],
    'chair': ['seat', 'stool'],
    'book': ['notebook', 'novel'],
    'knife': ['knives'],
  };

  static String _singularize(String token) {
    final t = token.toLowerCase().trim();
    if (t == 'knives') return 'knife';
    if (t.length > 3 && t.endsWith('es') && !t.endsWith('sses')) {
      return t.substring(0, t.length - 2);
    }
    if (t.length > 3 && t.endsWith('s') && !t.endsWith('ss')) {
      return t.substring(0, t.length - 1);
    }
    return t;
  }

  /// Returns true if [query] refers to COCO detection [label] directly, via plural, or via synonym.
  static bool matchesQueryLabel(String query, String label) {
    final qLower = query.toLowerCase();
    final lLower = label.toLowerCase();
    if (qLower.contains(lLower)) return true;

    final qTokens = RegExp(r'[a-z0-9]+')
        .allMatches(qLower)
        .map((m) => _singularize(m.group(0)!))
        .toSet();
    final lNorm = _singularize(lLower);
    if (qTokens.contains(lNorm)) return true;

    final syns = _labelSynonyms[lLower];
    if (syns != null) {
      for (final syn in syns) {
        if (qLower.contains(syn) || qTokens.contains(_singularize(syn))) {
          return true;
        }
      }
    }
    return false;
  }

  /// Finds all detections matching [query], sorted by confidence descending.
  static List<Detection> findMatchingDetections(String query, List<Detection> detections) {
    final matches = detections.where((d) => matchesQueryLabel(query, d.label)).toList()
      ..sort((a, b) => b.confidence.compareTo(a.confidence));
    return matches;
  }

  /// Estimates coarse proximity from normalized bounding box area.
  static String describeProximity(BoundingBox box) {
    final area = ((box.right - box.left) * (box.bottom - box.top)).abs();
    if (area >= 0.22) return 'very close';
    if (area >= 0.06) return 'within reach';
    return 'further back';
  }

  /// Maps normalized bounding box coordinates to 9-region spatial categories
  static String calculateSpatialGridPosition(BoundingBox box) {
    final double centerX = (box.left + box.right) / 2.0;
    final double centerY = (box.top + box.bottom) / 2.0;

    String horizontal = 'center';
    if (centerX < 0.33) {
      horizontal = 'left';
    } else if (centerX > 0.66) {
      horizontal = 'right';
    }

    String vertical = 'center';
    if (centerY < 0.33) {
      vertical = 'upper';
    } else if (centerY > 0.66) {
      vertical = 'lower';
    }

    if (horizontal == 'center' && vertical == 'center') {
      return 'center';
    }
    return '$vertical-$horizontal';
  }

  /// Converts spatial grid string to spoken natural language direction
  static String formatSpokenSpatialDirection(String spatialGrid) {
    switch (spatialGrid) {
      case 'upper-left':
        return 'to your upper left';
      case 'upper-center':
        return 'directly ahead in the upper area';
      case 'upper-right':
        return 'to your upper right';
      case 'center-left':
        return 'slightly to your left';
      case 'center':
        return 'directly in front of you';
      case 'center-right':
        return 'slightly to your right';
      case 'lower-left':
        return 'to your lower left';
      case 'lower-center':
        return 'directly ahead near the bottom';
      case 'lower-right':
        return 'to your lower right';
      default:
        return 'in front of you';
    }
  }

  /// Generates non-hallucinating scene description from verified detections
  static String generateSceneDescription(List<Detection> detections) {
    if (detections.isEmpty) {
      return 'No objects were detected in the view. Please ensure lighting is adequate and position the object in front of the camera.';
    }

    final List<String> highConfidenceDescriptions = [];
    final List<String> lowConfidenceDescriptions = [];

    for (final d in detections) {
      final String direction = formatSpokenSpatialDirection(calculateSpatialGridPosition(d.boundingBox));
      if (d.confidence >= 0.85) {
        highConfidenceDescriptions.add('a ${d.label} $direction');
      } else {
        lowConfidenceDescriptions.add('what appears to be a ${d.label} $direction');
      }
    }

    final List<String> parts = [];
    if (highConfidenceDescriptions.isNotEmpty) {
      parts.add('I can clearly see ${highConfidenceDescriptions.join(", ")}.');
    }
    if (lowConfidenceDescriptions.isNotEmpty) {
      parts.add('Additionally, I can see ${lowConfidenceDescriptions.join(", ")}, but with lower certainty.');
    }

    return parts.join(' ');
  }

  /// Generates response for targeted object search, counting, or location query
  static String answerObjectQuery(String userQuery, List<Detection> detections) {
    final String queryLower = userQuery.toLowerCase();
    final bool isCountQuery = queryLower.contains('how many');

    if (detections.isEmpty) {
      return isCountQuery
          ? 'I count zero matching objects in the current view.'
          : 'I do not detect any objects matching your query in the current frame.';
    }

    final matchingDetections = findMatchingDetections(userQuery, detections);

    if (matchingDetections.isEmpty) {
      final isGenericIdentify = RegExp(
        r'\b(?:what object|what thing|what item|identify this|what is this|what is that|describe this|tell me what)\b',
      ).hasMatch(queryLower);
      final isGenericCount = isCountQuery &&
          RegExp(r'\b(?:objects?|items?|things?)\b').hasMatch(queryLower);

      if (isGenericCount) {
        final summary = detections.take(4).map((d) => 'a ${d.label}').join(', ');
        return 'I count ${detections.length} object${detections.length == 1 ? '' : 's'}: $summary.';
      }
      if (isGenericIdentify) {
        final ranked = List<Detection>.from(detections)
          ..sort((a, b) {
            final areaA = (a.boundingBox.right - a.boundingBox.left) *
                (a.boundingBox.bottom - a.boundingBox.top);
            final areaB = (b.boundingBox.right - b.boundingBox.left) *
                (b.boundingBox.bottom - b.boundingBox.top);
            return (areaB * b.confidence).compareTo(areaA * a.confidence);
          });
        final mainObj = ranked.first;
        final dir = formatSpokenSpatialDirection(calculateSpatialGridPosition(mainObj.boundingBox));
        final prox = describeProximity(mainObj.boundingBox);
        final others = ranked
            .skip(1)
            .map((d) => d.label)
            .where((l) => l != mainObj.label)
            .toSet()
            .take(3)
            .toList();
        final extraText = others.isEmpty ? '' : ' I also see ${others.join(', ')}.';
        return 'This looks like a ${mainObj.label} $dir ($prox).$extraText';
      }
      if (isCountQuery) {
        final names = detections.map((d) => d.label).toSet().join(', ');
        return 'I count zero matching items, though I see: $names.';
      }
      final names = detections.map((d) => d.label).toSet().join(', ');
      return 'I could not find that specific item, but I currently see: $names.';
    }

    if (isCountQuery) {
      final count = matchingDetections.length;
      final label = matchingDetections.first.label;
      final locs = matchingDetections
          .take(4)
          .map((m) => formatSpokenSpatialDirection(calculateSpatialGridPosition(m.boundingBox)))
          .join(', and ');
      return 'I count $count $label${count == 1 ? '' : 's'}: $locs.';
    }

    final firstMatch = matchingDetections.first;
    final direction = formatSpokenSpatialDirection(calculateSpatialGridPosition(firstMatch.boundingBox));
    final prox = describeProximity(firstMatch.boundingBox);

    if (matchingDetections.length > 1) {
      final extra = matchingDetections.length - 1;
      return 'I found ${matchingDetections.length} ${firstMatch.label}s; the closest or clearest is located $direction ($prox), with $extra more in view.';
    }

    if (firstMatch.confidence >= 0.85) {
      return 'The ${firstMatch.label} is located $direction ($prox).';
    } else {
      return 'I see what appears to be a ${firstMatch.label} $direction ($prox), but I am not fully certain.';
    }
  }

  /// Prioritizes potential floor/path obstacles by area (proximity) descending.
  static String describeHazards(List<Detection> detections, Set<String> hazardLabels) {
    final hazards = detections.where((d) => hazardLabels.contains(d.label.toLowerCase())).toList()
      ..sort((a, b) {
        final areaA = (a.boundingBox.right - a.boundingBox.left) * (a.boundingBox.bottom - a.boundingBox.top);
        final areaB = (b.boundingBox.right - b.boundingBox.left) * (b.boundingBox.bottom - b.boundingBox.top);
        return areaB.compareTo(areaA);
      });

    if (hazards.isNotEmpty) {
      final desc = hazards.take(4).map((h) {
        final dir = formatSpokenSpatialDirection(calculateSpatialGridPosition(h.boundingBox));
        final prox = describeProximity(h.boundingBox);
        return 'a ${h.label} $dir ($prox)';
      }).join(', ');
      return 'Caution: potential obstacles detected in your path: $desc.';
    }
    if (detections.isNotEmpty) {
      return 'No typical floor obstacles flagged. ${generateSceneDescription(detections)}';
    }
    return 'No obstacles detected on-device. Please still proceed carefully.';
  }
}
