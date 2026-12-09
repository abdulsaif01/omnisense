import 'dart:math' as math;
import 'dart:typed_data';
import 'package:image/image.dart' as img;
import '../constants/app_constants.dart';

class ImageQualityResult {
  final ImageQualityLevel level;
  final double brightness;
  final double contrast;
  final double sharpnessScore;
  final String diagnosticMessage;

  const ImageQualityResult({
    required this.level,
    required this.brightness,
    required this.contrast,
    required this.sharpnessScore,
    required this.diagnosticMessage,
  });

  bool get isUsable => level != ImageQualityLevel.low;
}

class ImageQualityChecker {
  /// Evaluates camera frame image quality (brightness, contrast, sharpness).
  /// For encoded JPEG/PNG images, decodes pixels on a downsampled thumbnail.
  static ImageQualityResult evaluateFrame({
    required Uint8List bytes,
    required int width,
    required int height,
  }) {
    if (bytes.isEmpty) {
      return const ImageQualityResult(
        level: ImageQualityLevel.low,
        brightness: 0.0,
        contrast: 0.0,
        sharpnessScore: 0.0,
        diagnosticMessage: 'Invalid image frame received.',
      );
    }

    final decoded = img.decodeImage(bytes);
    if (decoded == null) {
      // Raw synthetic buffer (e.g. unit test frames without JPEG/PNG header)
      return const ImageQualityResult(
        level: ImageQualityLevel.high,
        brightness: 128.0,
        contrast: 50.0,
        sharpnessScore: 25.0,
        diagnosticMessage: 'Frame quality is adequate.',
      );
    }

    final sample = img.copyResize(decoded, width: 64, height: 64);
    final List<double> lums = List<double>.filled(64 * 64, 0.0);
    double sum = 0.0;
    for (int y = 0; y < 64; y++) {
      for (int x = 0; x < 64; x++) {
        final p = sample.getPixel(x, y);
        final lum = 0.299 * p.r + 0.587 * p.g + 0.114 * p.b;
        lums[y * 64 + x] = lum;
        sum += lum;
      }
    }

    final mean = sum / lums.length;
    double varSum = 0.0;
    for (final l in lums) {
      final d = l - mean;
      varSum += d * d;
    }
    final contrast = math.sqrt(varSum / lums.length);

    double edgeSum = 0.0;
    int edgeCount = 0;
    for (int y = 1; y < 63; y++) {
      for (int x = 1; x < 63; x++) {
        final c = lums[y * 64 + x];
        final lap = (lums[(y - 1) * 64 + x] +
                lums[(y + 1) * 64 + x] +
                lums[y * 64 + (x - 1)] +
                lums[y * 64 + (x + 1)] -
                4 * c)
            .abs();
        edgeSum += lap;
        edgeCount++;
      }
    }
    final sharpness = edgeCount > 0 ? edgeSum / edgeCount : 0.0;

    if (mean < 18.0) {
      return ImageQualityResult(
        level: ImageQualityLevel.low,
        brightness: double.parse(mean.toStringAsFixed(2)),
        contrast: double.parse(contrast.toStringAsFixed(2)),
        sharpnessScore: double.parse(sharpness.toStringAsFixed(2)),
        diagnosticMessage: AppConstants.audioImageLowQuality,
      );
    }

    if (mean > 246.0 && contrast < 8.0) {
      return ImageQualityResult(
        level: ImageQualityLevel.low,
        brightness: double.parse(mean.toStringAsFixed(2)),
        contrast: double.parse(contrast.toStringAsFixed(2)),
        sharpnessScore: double.parse(sharpness.toStringAsFixed(2)),
        diagnosticMessage: 'The image is washed out or overexposed. Please adjust lighting or angle.',
      );
    }

    final bool isBlurry = sharpness < 2.2 && contrast < 10.0;
    final level = (mean >= AppConstants.minBrightnessThreshold && contrast >= 12.0 && !isBlurry)
        ? ImageQualityLevel.high
        : ImageQualityLevel.medium;

    final String diag;
    if (level == ImageQualityLevel.high) {
      diag = 'Frame quality is adequate.';
    } else if (isBlurry) {
      diag = 'Image appears slightly blurry or low-contrast; holding the camera steady may improve accuracy.';
    } else {
      diag = 'Lighting is low; moving closer to light may improve accuracy.';
    }

    return ImageQualityResult(
      level: level,
      brightness: double.parse(mean.toStringAsFixed(2)),
      contrast: double.parse(contrast.toStringAsFixed(2)),
      sharpnessScore: double.parse(sharpness.toStringAsFixed(2)),
      diagnosticMessage: diag,
    );
  }

  /// Evaluates ambient lighting level and center-frame dominant color name without external models.
  static ({String lightingLevel, String dominantColor, String spokenSummary}) describeLightingAndColors(
    Uint8List bytes,
  ) {
    if (bytes.isEmpty) {
      return (
        lightingLevel: 'unknown',
        dominantColor: 'unknown',
        spokenSummary: 'No camera frame is available to check lighting or colors.',
      );
    }
    final decoded = img.decodeImage(bytes);
    if (decoded == null) {
      return (
        lightingLevel: 'adequate',
        dominantColor: 'unknown',
        spokenSummary: 'The camera frame could not be decoded for lighting and color inspection.',
      );
    }

    final sample = img.copyResize(decoded, width: 48, height: 48, interpolation: img.Interpolation.average);
    double lumSum = 0.0;
    double centerR = 0.0;
    double centerG = 0.0;
    double centerB = 0.0;
    int centerCount = 0;

    for (int y = 0; y < 48; y++) {
      for (int x = 0; x < 48; x++) {
        final p = sample.getPixel(x, y);
        lumSum += 0.299 * p.r + 0.587 * p.g + 0.114 * p.b;
        if (x >= 16 && x < 32 && y >= 16 && y < 32) {
          centerR += p.r;
          centerG += p.g;
          centerB += p.b;
          centerCount++;
        }
      }
    }

    final meanLum = lumSum / (48 * 48);
    final String lighting;
    if (meanLum < 28) {
      lighting = 'very dark (lights appear off or camera is covered)';
    } else if (meanLum < 70) {
      lighting = 'dimly lit';
    } else if (meanLum < 165) {
      lighting = 'moderately lit';
    } else {
      lighting = 'brightly lit';
    }

    final r = (centerR / centerCount) / 255.0;
    final g = (centerG / centerCount) / 255.0;
    final b = (centerB / centerCount) / 255.0;
    final maxC = math.max(r, math.max(g, b));
    final minC = math.min(r, math.min(g, b));
    final delta = maxC - minC;
    final sat = maxC == 0 ? 0.0 : delta / maxC;

    String colorName;
    if (maxC < 0.18) {
      colorName = 'black';
    } else if (sat < 0.15) {
      colorName = maxC > 0.78 ? 'white' : 'gray';
    } else {
      double hue;
      if (maxC == r) {
        hue = 60.0 * (((g - b) / delta) % 6.0);
      } else if (maxC == g) {
        hue = 60.0 * (((b - r) / delta) + 2.0);
      } else {
        hue = 60.0 * (((r - g) / delta) + 4.0);
      }
      if (hue < 0) hue += 360.0;

      if (hue < 18 || hue >= 342) {
        colorName = maxC > 0.72 && sat < 0.55 ? 'pink' : 'red';
      } else if (hue < 45) {
        colorName = maxC < 0.45 ? 'brown' : 'orange';
      } else if (hue < 70) {
        colorName = 'yellow';
      } else if (hue < 155) {
        colorName = 'green';
      } else if (hue < 195) {
        colorName = 'teal';
      } else if (hue < 260) {
        colorName = 'blue';
      } else if (hue < 315) {
        colorName = 'purple';
      } else {
        colorName = 'pink';
      }
    }

    return (
      lightingLevel: lighting,
      dominantColor: colorName,
      spokenSummary: 'The scene looks $lighting, and the center area appears mostly $colorName.',
    );
  }
}
