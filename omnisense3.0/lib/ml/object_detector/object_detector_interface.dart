import 'dart:typed_data';

class BoundingBox {
  final double left;
  final double top;
  final double right;
  final double bottom;

  const BoundingBox({
    required this.left,
    required this.top,
    required this.right,
    required this.bottom,
  });

  Map<String, dynamic> toJson() => {
        'left': left,
        'top': top,
        'right': right,
        'bottom': bottom,
      };

  String get spatialLocation {
    final centerX = (left + right) / 2;
    final centerY = (top + bottom) / 2;

    String horiz = 'center';
    if (centerX < 0.35) {
      horiz = 'left';
    } else if (centerX > 0.65) {
      horiz = 'right';
    }

    String vert = 'center';
    if (centerY < 0.35) {
      vert = 'upper';
    } else if (centerY > 0.65) {
      vert = 'lower';
    }

    if (horiz == 'center' && vert == 'center') {
      return 'center';
    }
    return '$vert-$horiz';
  }
}

class Detection {
  final String label;
  final double confidence;
  final BoundingBox boundingBox;

  const Detection({
    required this.label,
    required this.confidence,
    required this.boundingBox,
  });

  Map<String, dynamic> toJson() => {
        'label': label,
        'confidence': confidence,
        'boundingBox': boundingBox.toJson(),
      };
}

abstract class ObjectDetectionService {
  Future<void> initialize();
  Future<List<Detection>> detect(Uint8List imageBytes);
  void dispose();
}
