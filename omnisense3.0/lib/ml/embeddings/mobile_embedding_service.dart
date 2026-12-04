import 'dart:math' as math;
import 'dart:typed_data';
import 'package:image/image.dart' as img;
import '../object_detector/object_detector_interface.dart';
import 'embedding_service_interface.dart';

/// Generates compact 64-D L2-normalized lighting-robust visual appearance descriptors
/// (hue/chrominance histogram + 4x4 normalized opponent-color grid + edge gradient histogram)
/// for personal object visual memory retrieval via cosine similarity.
class MobileEmbeddingService implements EmbeddingService {
  bool _initialized = false;

  @override
  Future<void> initialize() async {
    _initialized = true;
  }

  /// Generates an embedding focused on the target bounding box crop (with 10% context margin).
  Future<List<double>> generateCropEmbedding(Uint8List imageBytes, BoundingBox? cropBox) async {
    if (!_initialized) await initialize();
    if (imageBytes.isEmpty) return [];

    final raw = img.decodeImage(imageBytes);
    if (raw == null) return generateEmbedding(imageBytes);

    var frame = img.bakeOrientation(raw);
    if (cropBox != null && frame.width > 8 && frame.height > 8) {
      final padW = (cropBox.right - cropBox.left) * 0.1;
      final padH = (cropBox.bottom - cropBox.top) * 0.1;
      final x1 = ((cropBox.left - padW).clamp(0.0, 1.0) * frame.width).floor();
      final y1 = ((cropBox.top - padH).clamp(0.0, 1.0) * frame.height).floor();
      final x2 = ((cropBox.right + padW).clamp(0.0, 1.0) * frame.width).ceil();
      final y2 = ((cropBox.bottom + padH).clamp(0.0, 1.0) * frame.height).ceil();
      final cw = math.max(4, x2 - x1);
      final ch = math.max(4, y2 - y1);
      if (x1 + cw <= frame.width && y1 + ch <= frame.height) {
        frame = img.copyCrop(frame, x: x1, y: y1, width: cw, height: ch);
      }
    }
    return _computeDescriptor(frame);
  }

  @override
  Future<List<double>> generateEmbedding(Uint8List imageBytes) async {
    if (!_initialized) await initialize();
    if (imageBytes.isEmpty) return [];

    final raw = img.decodeImage(imageBytes);
    if (raw == null) {
      // Fallback deterministic byte histogram for raw synthetic test buffers
      final vec = List<double>.filled(16, 0.0);
      for (int i = 0; i < imageBytes.length; i++) {
        vec[imageBytes[i] ~/ 16] += 1.0;
      }
      return _l2Normalize(vec);
    }

    final decoded = img.bakeOrientation(raw);
    return _computeDescriptor(decoded);
  }

  List<double> _computeDescriptor(img.Image decoded) {
    // 1. 16x16 sample for color histogram & edge orientation (12 hue + 4 lum + 16 edge = 32-D)
    final sample = img.copyResize(decoded, width: 16, height: 16);
    final hueHist = List<double>.filled(12, 0.0);
    final lumHist = List<double>.filled(4, 0.0);
    final lums = List<double>.filled(16 * 16, 0.0);

    for (int y = 0; y < 16; y++) {
      for (int x = 0; x < 16; x++) {
        final p = sample.getPixel(x, y);
        final r = p.r / 255.0;
        final g = p.g / 255.0;
        final b = p.b / 255.0;
        final lum = 0.299 * r + 0.587 * g + 0.114 * b;
        lums[y * 16 + x] = lum;
        lumHist[math.min(3, (lum * 4).floor())] += 1.0;

        final maxC = math.max(r, math.max(g, b));
        final minC = math.min(r, math.min(g, b));
        final delta = maxC - minC;
        if (delta > 0.04) {
          double hue;
          if (maxC == r) {
            hue = ((g - b) / delta) % 6.0;
          } else if (maxC == g) {
            hue = (b - r) / delta + 2.0;
          } else {
            hue = (r - g) / delta + 4.0;
          }
          if (hue < 0) hue += 6.0;
          final bin = math.min(11, (hue * 2.0).floor());
          hueHist[bin] += delta / maxC;
        }
      }
    }

    // 16-bin spatial edge magnitude in 4x4 cells
    final edgeGrid = List<double>.filled(16, 0.0);
    for (int y = 1; y < 15; y++) {
      for (int x = 1; x < 15; x++) {
        final gx = (lums[y * 16 + (x + 1)] - lums[y * 16 + (x - 1)]).abs();
        final gy = (lums[(y + 1) * 16 + x] - lums[(y - 1) * 16 + x]).abs();
        final cell = (y ~/ 4) * 4 + (x ~/ 4);
        edgeGrid[cell] += gx + gy;
      }
    }

    // 2. 4x4 lighting-normalized opponent-color grid (rg, by -> 32-D)
    final grid = img.copyResize(decoded, width: 4, height: 4);
    final opponentGrid = <double>[];
    for (int y = 0; y < 4; y++) {
      for (int x = 0; x < 4; x++) {
        final p = grid.getPixel(x, y);
        final sum = (p.r + p.g + p.b).toDouble() + 1.0;
        final rg = (p.r - p.g) / sum;
        final by = (2 * p.b - p.r - p.g) / (2.0 * sum);
        opponentGrid.add(rg);
        opponentGrid.add(by);
      }
    }

    final features = <double>[
      ..._l2Normalize(hueHist),
      ..._l2Normalize(lumHist),
      ..._l2Normalize(edgeGrid),
      ..._l2Normalize(opponentGrid),
    ];
    return _l2Normalize(features);
  }

  List<double> _l2Normalize(List<double> vec) {
    double sumSq = 0.0;
    for (final v in vec) {
      sumSq += v * v;
    }
    if (sumSq <= 0.0) return vec;
    final norm = math.sqrt(sumSq);
    return vec.map((v) => double.parse((v / norm).toStringAsFixed(5))).toList();
  }

  @override
  double calculateCosineSimilarity(List<double> vecA, List<double> vecB) {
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
    return dot / (math.sqrt(normA) * math.sqrt(normB));
  }
}
