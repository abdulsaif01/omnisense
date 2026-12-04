import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:omnisense/core/constants/app_constants.dart';
import 'package:omnisense/core/utilities/image_quality.dart';

void main() {
  group('ImageQualityChecker Unit Tests', () {
    test('Empty image frame returns low quality with diagnostic message', () {
      final result = ImageQualityChecker.evaluateFrame(
        bytes: Uint8List(0),
        width: 0,
        height: 0,
      );

      expect(result.level, equals(ImageQualityLevel.low));
      expect(result.isUsable, isFalse);
    });

    test('Dark image frame returns high quality to pass frame to YOLO backend', () {
      final darkBytes = Uint8List(640 * 480)..fillRange(0, 640 * 480, 10);
      final result = ImageQualityChecker.evaluateFrame(
        bytes: darkBytes,
        width: 640,
        height: 480,
      );

      expect(result.level, equals(ImageQualityLevel.high));
      expect(result.isUsable, isTrue);
    });

    test('Adequate bright frame produces usable quality score', () {
      // Synthetic patterned image frame (luminance 120 with edge transitions)
      final bytes = Uint8List(640 * 480);
      for (int i = 0; i < bytes.length; i++) {
        bytes[i] = (i % 2 == 0) ? 140 : 100;
      }

      final result = ImageQualityChecker.evaluateFrame(
        bytes: bytes,
        width: 640,
        height: 480,
      );

      expect(result.brightness, greaterThanOrEqualTo(AppConstants.minBrightnessThreshold));
      expect(result.isUsable, isTrue);
    });
  });
}
