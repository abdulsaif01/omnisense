import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// On-device OCR engine backed by Google ML Kit Text Recognition.
/// Applies EXIF orientation baking and small-label upscaling for higher accuracy.
/// Safely returns empty string on unsupported platforms or headless tests.
class OnDeviceOcrService {
  TextRecognizer? _recognizer;

  Future<void> initialize() async {
    if (_recognizer != null || kIsWeb) return;
    try {
      _recognizer = TextRecognizer(script: TextRecognitionScript.latin);
    } catch (e) {
      debugPrint('[ON-DEVICE OCR] ML Kit initialization skipped: $e');
      _recognizer = null;
    }
  }

  /// Preprocesses image bytes for OCR: bakes EXIF orientation and upscales small frames.
  static Uint8List preprocessForOcr(Uint8List imageBytes) {
    if (imageBytes.isEmpty) return imageBytes;
    final decoded = img.decodeImage(imageBytes);
    if (decoded == null) return imageBytes;

    var processed = img.bakeOrientation(decoded);
    final minDim = math.min(processed.width, processed.height);
    if (minDim > 0 && minDim < 640) {
      final scale = 640 / minDim;
      processed = img.copyResize(
        processed,
        width: (processed.width * scale).round(),
        height: (processed.height * scale).round(),
        interpolation: img.Interpolation.linear,
      );
    }
    return Uint8List.fromList(img.encodeJpg(processed, quality: 92));
  }

  Future<String> extractTextFromBytes(Uint8List imageBytes, {String? filePath}) async {
    if (imageBytes.isEmpty && (filePath == null || filePath.isEmpty)) return '';
    await initialize();
    if (_recognizer == null) return '';

    File? tempFile;
    try {
      String targetPath;
      if (imageBytes.isNotEmpty) {
        final preparedBytes = preprocessForOcr(imageBytes);
        final tempDir = await getTemporaryDirectory();
        targetPath = p.join(tempDir.path, 'omnisense_ocr_${DateTime.now().millisecondsSinceEpoch}.jpg');
        tempFile = File(targetPath);
        await tempFile.writeAsBytes(preparedBytes, flush: true);
      } else if (filePath != null && filePath.isNotEmpty && File(filePath).existsSync()) {
        targetPath = filePath;
      } else {
        return '';
      }

      final inputImage = InputImage.fromFilePath(targetPath);
      final recognized = await _recognizer!.processImage(inputImage);
      return recognized.text.trim();
    } catch (e) {
      debugPrint('[ON-DEVICE OCR] Text recognition error: $e');
      return '';
    } finally {
      if (tempFile != null && tempFile.existsSync()) {
        try {
          await tempFile.delete();
        } catch (_) {}
      }
    }
  }

  Future<void> dispose() async {
    try {
      await _recognizer?.close();
    } catch (_) {}
    _recognizer = null;
  }
}
