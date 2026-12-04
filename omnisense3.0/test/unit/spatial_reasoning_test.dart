import 'package:flutter_test/flutter_test.dart';
import 'package:omnisense/features/vision/spatial_reasoning_engine.dart';
import 'package:omnisense/ml/object_detector/object_detector_interface.dart';

void main() {
  group('SpatialReasoningEngine Unit Tests', () {
    test('BoundingBox maps correctly to 9 spatial grid positions', () {
      // Upper-right
      const boxUpperRight = BoundingBox(left: 0.70, top: 0.10, right: 0.90, bottom: 0.30);
      expect(SpatialReasoningEngine.calculateSpatialGridPosition(boxUpperRight), equals('upper-right'));

      // Center
      const boxCenter = BoundingBox(left: 0.40, top: 0.40, right: 0.60, bottom: 0.60);
      expect(SpatialReasoningEngine.calculateSpatialGridPosition(boxCenter), equals('center'));

      // Lower-left
      const boxLowerLeft = BoundingBox(left: 0.05, top: 0.70, right: 0.25, bottom: 0.90);
      expect(SpatialReasoningEngine.calculateSpatialGridPosition(boxLowerLeft), equals('lower-left'));
    });

    test('generateSceneDescription formats non-hallucinating natural language', () {
      final detections = [
        const Detection(
          label: 'bottle',
          confidence: 0.92,
          boundingBox: BoundingBox(left: 0.70, top: 0.10, right: 0.90, bottom: 0.30),
        ),
        const Detection(
          label: 'phone',
          confidence: 0.94,
          boundingBox: BoundingBox(left: 0.05, top: 0.70, right: 0.25, bottom: 0.90),
        ),
      ];

      final description = SpatialReasoningEngine.generateSceneDescription(detections);
      expect(description, contains('bottle to your upper right'));
      expect(description, contains('phone to your lower left'));
    });

    test('answerObjectQuery locates specific requested target object', () {
      final detections = [
        const Detection(
          label: 'bottle',
          confidence: 0.91,
          boundingBox: BoundingBox(left: 0.70, top: 0.10, right: 0.90, bottom: 0.30),
        ),
      ];

      final response = SpatialReasoningEngine.answerObjectQuery('Where is the bottle?', detections);
      expect(response, contains('bottle is located to your upper right'));
    });
  });
}
