import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:image/image.dart' as img;
import '../../data/database/local_database_helper.dart';
import '../../ml/object_detector/object_detector_interface.dart';
import 'spatial_reasoning_engine.dart';

class MovedObjectInfo {
  final String label;
  final String fromRegion;
  final String toRegion;
  final double distance;

  const MovedObjectInfo({
    required this.label,
    required this.fromRegion,
    required this.toRegion,
    required this.distance,
  });
}

class ChangeDetectionResult {
  final bool hasBaseline;
  final List<String> added;
  final List<String> removed;
  final List<MovedObjectInfo> moved;
  final double visualDiffScore;
  final String summary;

  const ChangeDetectionResult({
    required this.hasBaseline,
    required this.added,
    required this.removed,
    required this.moved,
    required this.visualDiffScore,
    required this.summary,
  });
}

class ChangeDetectionEngine {
  static const double moveDistanceThreshold = 0.14;
  static const double visualDiffThreshold = 0.12;

  /// Computes a normalized 8x8 grayscale luminance signature from image bytes.
  static List<double> computeGridSignature(Uint8List imageBytes, {int gridSize = 8}) {
    if (imageBytes.isEmpty) return [];
    final raw = img.decodeImage(imageBytes);
    if (raw == null) return [];
    final decoded = img.bakeOrientation(raw);

    final resized = img.copyResize(decoded, width: gridSize, height: gridSize);
    final List<double> sig = [];
    for (int y = 0; y < gridSize; y++) {
      for (int x = 0; x < gridSize; x++) {
        final p = resized.getPixel(x, y);
        final lum = (0.299 * p.r + 0.587 * p.g + 0.114 * p.b) / 255.0;
        sig.add(double.parse(lum.toStringAsFixed(4)));
      }
    }
    return sig;
  }

  static double computeVisualDiff(List<double> sigA, List<double> sigB) {
    if (sigA.isEmpty || sigB.isEmpty || sigA.length != sigB.length) return 0.0;
    double sum = 0.0;
    for (int i = 0; i < sigA.length; i++) {
      sum += (sigA[i] - sigB[i]).abs();
    }
    return double.parse((sum / sigA.length).toStringAsFixed(4));
  }

  /// Lighting-invariant structural diff (subtracts frame mean luminance before L1 diff).
  static double computeStructuralDiff(List<double> sigA, List<double> sigB) {
    if (sigA.isEmpty || sigB.isEmpty || sigA.length != sigB.length) return 0.0;
    final meanA = sigA.reduce((a, b) => a + b) / sigA.length;
    final meanB = sigB.reduce((a, b) => a + b) / sigB.length;
    double sum = 0.0;
    for (int i = 0; i < sigA.length; i++) {
      sum += ((sigA[i] - meanA) - (sigB[i] - meanB)).abs();
    }
    return double.parse((sum / sigA.length).toStringAsFixed(4));
  }

  static bool isBaselineSaveQuery(String query) {
    final q = query.toLowerCase();
    return RegExp(r'\b(?:save|set|update|reset|capture|record)\b.+\bbaseline\b').hasMatch(q) ||
        q.contains('new baseline');
  }

  static Future<void> saveBaseline({
    String sceneName = 'default',
    required List<Detection> detections,
    required List<double> gridSignature,
  }) async {
    final db = await LocalDatabaseHelper.instance;
    final objectsJson = json.encode(detections.map((d) => d.toJson()).toList());
    final sigJson = json.encode(gridSignature);

    await db.rawInsert(
      '''
      INSERT OR REPLACE INTO scene_baselines (sceneName, objectsJson, gridSignatureJson, timestamp)
      VALUES (?, ?, ?, ?)
      ''',
      [sceneName, objectsJson, sigJson, DateTime.now().toIso8601String()],
    );
  }

  static Future<({List<Detection> detections, List<double> gridSignature, String timestamp})?> getBaseline({
    String sceneName = 'default',
  }) async {
    try {
      final db = await LocalDatabaseHelper.instance;
      final rows = await db.query(
        'scene_baselines',
        where: 'sceneName = ?',
        whereArgs: [sceneName],
      );
      if (rows.isEmpty) return null;

      final row = rows.first;
      final List<dynamic> rawObjs = json.decode(row['objectsJson'] as String? ?? '[]');
      final detections = rawObjs.map((o) {
        final map = Map<String, dynamic>.from(o as Map);
        final boxMap = Map<String, dynamic>.from(map['boundingBox'] as Map);
        return Detection(
          label: map['label'] as String,
          confidence: (map['confidence'] as num).toDouble(),
          boundingBox: BoundingBox(
            left: (boxMap['left'] as num).toDouble(),
            top: (boxMap['top'] as num).toDouble(),
            right: (boxMap['right'] as num).toDouble(),
            bottom: (boxMap['bottom'] as num).toDouble(),
          ),
        );
      }).toList();

      final List<dynamic> rawSig = json.decode(row['gridSignatureJson'] as String? ?? '[]');
      final gridSig = rawSig.map((e) => (e as num).toDouble()).toList();
      return (
        detections: detections,
        gridSignature: gridSig,
        timestamp: (row['timestamp'] as String?) ?? '',
      );
    } catch (_) {
      return null;
    }
  }

  static Future<ChangeDetectionResult> compareWithBaseline({
    String sceneName = 'default',
    required List<Detection> currentDetections,
    required List<double> currentGridSignature,
    String query = '',
    bool updateBaseline = false,
  }) async {
    final filteredCurrent = currentDetections.where((d) => d.confidence >= 0.30).toList();
    final baseline = await getBaseline(sceneName: sceneName);
    if (baseline == null || isBaselineSaveQuery(query)) {
      await saveBaseline(
        sceneName: sceneName,
        detections: filteredCurrent,
        gridSignature: currentGridSignature,
      );
      final labels = filteredCurrent.map((d) => d.label).toList();
      final prefix = baseline == null ? 'No previous baseline existed, so I saved' : 'Updated and saved';
      final summary = labels.isNotEmpty
          ? '$prefix the current view with ${labels.length} object(s) (${labels.join(", ")}) as your baseline.'
          : '$prefix the current scene as your baseline for future change checks.';
      return ChangeDetectionResult(
        hasBaseline: baseline != null,
        added: const [],
        removed: const [],
        moved: const [],
        visualDiffScore: 0.0,
        summary: summary,
      );
    }

    final remainingCurrent = List<Detection>.from(filteredCurrent);
    final List<Detection> removed = [];
    final List<MovedObjectInfo> moved = [];
    final List<Detection> unchanged = [];

    for (final baseObj in baseline.detections) {
      final baseLabel = baseObj.label.toLowerCase();
      int? bestIdx;
      double bestDist = 999.0;

      final bx = (baseObj.boundingBox.left + baseObj.boundingBox.right) / 2.0;
      final by = (baseObj.boundingBox.top + baseObj.boundingBox.bottom) / 2.0;

      for (int i = 0; i < remainingCurrent.length; i++) {
        final cur = remainingCurrent[i];
        if (cur.label.toLowerCase() != baseLabel) continue;
        final cx = (cur.boundingBox.left + cur.boundingBox.right) / 2.0;
        final cy = (cur.boundingBox.top + cur.boundingBox.bottom) / 2.0;
        final dist = math.sqrt((cx - bx) * (cx - bx) + (cy - by) * (cy - by));
        if (dist < bestDist) {
          bestDist = dist;
          bestIdx = i;
        }
      }

      if (bestIdx == null) {
        removed.add(baseObj);
        continue;
      }

      final matched = remainingCurrent.removeAt(bestIdx);
      final oldLoc = baseObj.boundingBox.spatialLocation;
      final newLoc = matched.boundingBox.spatialLocation;
      if (bestDist >= moveDistanceThreshold || oldLoc != newLoc) {
        moved.add(
          MovedObjectInfo(
            label: baseObj.label,
            fromRegion: oldLoc,
            toRegion: newLoc,
            distance: double.parse(bestDist.toStringAsFixed(3)),
          ),
        );
      } else {
        unchanged.add(matched);
      }
    }

    final added = remainingCurrent;
    final visualDiff = computeVisualDiff(baseline.gridSignature, currentGridSignature);
    final structuralDiff = computeStructuralDiff(baseline.gridSignature, currentGridSignature);

    final List<String> parts = [];
    if (query.trim().isNotEmpty) {
      final targetedMoved = moved.where((m) => SpatialReasoningEngine.matchesQueryLabel(query, m.label)).toList();
      final targetedRemoved = removed.where((r) => SpatialReasoningEngine.matchesQueryLabel(query, r.label)).toList();
      final targetedUnchanged = unchanged.where((u) => SpatialReasoningEngine.matchesQueryLabel(query, u.label)).toList();
      final targetedAdded = added.where((a) => SpatialReasoningEngine.matchesQueryLabel(query, a.label)).toList();

      if (targetedMoved.isNotEmpty) {
        final m = targetedMoved.first;
        parts.add('Yes, your ${m.label} moved from ${m.fromRegion} to ${m.toRegion}.');
      } else if (targetedRemoved.isNotEmpty) {
        final r = targetedRemoved.first;
        parts.add('Your ${r.label} appears missing from its previous spot (${r.boundingBox.spatialLocation}).');
      } else if (targetedUnchanged.isNotEmpty) {
        final u = targetedUnchanged.first;
        parts.add('Yes, your ${u.label} is still in place (${u.boundingBox.spatialLocation}).');
      } else if (targetedAdded.isNotEmpty) {
        final a = targetedAdded.first;
        parts.add('A ${a.label} newly appeared at ${a.boundingBox.spatialLocation}.');
      }
    }

    if (added.isNotEmpty) {
      parts.add(
        'New item(s) appeared: ${added.map((d) => "${d.label} (${d.boundingBox.spatialLocation})").join(", ")}.',
      );
    }
    if (removed.isNotEmpty) {
      parts.add(
        'Missing item(s): ${removed.map((d) => "${d.label} (was ${d.boundingBox.spatialLocation})").join(", ")}.',
      );
    }
    if (moved.isNotEmpty) {
      parts.add(
        'Moved item(s): ${moved.map((m) => "${m.label} moved from ${m.fromRegion} to ${m.toRegion}").join(", ")}.',
      );
    }

    if (parts.isEmpty) {
      if (visualDiff >= visualDiffThreshold || structuralDiff >= 0.08) {
        parts.add(
          'Detected ambient visual changes in the scene (change score ${visualDiff.toStringAsFixed(2)}), though labeled objects remain in similar positions.',
        );
      } else {
        parts.add('No significant changes detected compared to your previous scene baseline.');
      }
    }

    if (updateBaseline) {
      await saveBaseline(
        sceneName: sceneName,
        detections: filteredCurrent,
        gridSignature: currentGridSignature,
      );
    }

    return ChangeDetectionResult(
      hasBaseline: true,
      added: added.map((d) => d.label).toList(),
      removed: removed.map((d) => d.label).toList(),
      moved: moved,
      visualDiffScore: visualDiff,
      summary: parts.join(' '),
    );
  }

  static Future<int> clearBaselines() async {
    try {
      final db = await LocalDatabaseHelper.instance;
      return await db.delete('scene_baselines');
    } catch (_) {
      return 0;
    }
  }
}
