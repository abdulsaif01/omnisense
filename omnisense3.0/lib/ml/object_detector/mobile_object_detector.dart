import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:image/image.dart' as img;
import 'package:tflite_flutter/tflite_flutter.dart';
import 'object_detector_interface.dart';

class MobileObjectDetector implements ObjectDetectionService {
  static const int inputSize = 320;
  static const double defaultConfThreshold = 0.18;
  static const double defaultIouThreshold = 0.45;

  Interpreter? _interpreter;
  List<String> _labels = [];
  bool _isInitialized = false;

  bool get isModelLoaded => _interpreter != null;

  @override
  Future<void> initialize() async {
    if (_isInitialized) return;

    try {
      final labelsRaw = await rootBundle.loadString('assets/models/coco_labels.txt');
      _labels = labelsRaw
          .split('\n')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
    } catch (e) {
      debugPrint('[ON-DEVICE YOLO] Could not load coco_labels.txt: $e');
      _labels = _defaultCocoLabels;
    }

    try {
      final options = InterpreterOptions()..threads = 2;
      _interpreter = await Interpreter.fromAsset(
        'assets/models/yolov8n_320.tflite',
        options: options,
      );
      _interpreter!.allocateTensors();
      debugPrint('[ON-DEVICE YOLO] TFLite YOLOv8n interpreter initialized (${_labels.length} classes).');
    } catch (e) {
      // Expected in headless unit tests or non-TFLite desktop environments
      debugPrint('[ON-DEVICE YOLO] TFLite interpreter unavailable: $e');
      _interpreter = null;
    }

    _isInitialized = true;
  }

  @override
  Future<List<Detection>> detect(Uint8List imageBytes) async {
    if (!_isInitialized) await initialize();
    if (imageBytes.isEmpty || _interpreter == null) return [];

    final rawDecoded = img.decodeImage(imageBytes);
    if (rawDecoded == null) return [];
    final decoded = img.bakeOrientation(rawDecoded);

    final origW = decoded.width;
    final origH = decoded.height;
    if (origW <= 0 || origH <= 0) return [];

    final sw = Stopwatch()..start();
    var detections = _runSinglePass(decoded, tag: 'full');

    // Second pass on a central 65% zoom crop when full-frame misses smaller/distant objects
    if (detections.isEmpty && origW >= 360 && origH >= 360) {
      final cropW = (origW * 0.65).round();
      final cropH = (origH * 0.65).round();
      final cropX = (origW - cropW) ~/ 2;
      final cropY = (origH - cropH) ~/ 2;
      final cropped = img.copyCrop(decoded, x: cropX, y: cropY, width: cropW, height: cropH);
      final zoomed = _runSinglePass(cropped, tag: 'center_zoom');
      detections = zoomed.map((d) {
        final l = ((cropX + d.boundingBox.left * cropW) / origW).clamp(0.0, 1.0);
        final t = ((cropY + d.boundingBox.top * cropH) / origH).clamp(0.0, 1.0);
        final r = ((cropX + d.boundingBox.right * cropW) / origW).clamp(0.0, 1.0);
        final b = ((cropY + d.boundingBox.bottom * cropH) / origH).clamp(0.0, 1.0);
        return Detection(
          label: d.label,
          confidence: d.confidence,
          boundingBox: BoundingBox(
            left: double.parse(l.toStringAsFixed(3)),
            top: double.parse(t.toStringAsFixed(3)),
            right: double.parse(r.toStringAsFixed(3)),
            bottom: double.parse(b.toStringAsFixed(3)),
          ),
        );
      }).toList();
    }
    sw.stop();

    debugPrint(
      '[ON-DEVICE YOLO] ${origW}x$origH in ${sw.elapsedMilliseconds}ms -> '
      '${detections.length} detection(s): '
      '${detections.map((d) => "${d.label}:${d.confidence}").join(", ")}',
    );
    return detections;
  }

  List<Detection> _runSinglePass(img.Image image, {String tag = 'full'}) {
    final origW = image.width;
    final origH = image.height;
    final inputTensor = _interpreter!.getInputTensor(0);
    final inShape = inputTensor.shape; // [1, H, W, 3] or [1, 3, H, W]
    final bool inputChannelsFirst = inShape.length == 4 && inShape[1] == 3 && inShape[3] != 3;
    final int targetH = inShape.length == 4 ? (inputChannelsFirst ? inShape[2] : inShape[1]) : inputSize;
    final int targetW = inShape.length == 4 ? (inputChannelsFirst ? inShape[3] : inShape[2]) : inputSize;

    // Letterbox resize with area-averaging interpolation to preserve object edges
    final scale = math.min(targetW / origW, targetH / origH);
    final newW = math.max(1, (origW * scale).round());
    final newH = math.max(1, (origH * scale).round());
    final padX = (targetW - newW) ~/ 2;
    final padY = (targetH - newH) ~/ 2;

    final resized = img.copyResize(
      image,
      width: newW,
      height: newH,
      interpolation: img.Interpolation.average,
    );
    final canvas = img.Image(width: targetW, height: targetH);
    img.fill(canvas, color: img.ColorRgb8(114, 114, 114));
    img.compositeImage(canvas, resized, dstX: padX, dstY: padY);

    final Object inputPayload;
    if (inputTensor.type == TensorType.uint8) {
      final bytes = Uint8List(1 * targetH * targetW * 3);
      if (inputChannelsFirst) {
        final plane = targetH * targetW;
        for (int y = 0; y < targetH; y++) {
          for (int x = 0; x < targetW; x++) {
            final p = canvas.getPixel(x, y);
            final i = y * targetW + x;
            bytes[i] = p.r.toInt();
            bytes[plane + i] = p.g.toInt();
            bytes[2 * plane + i] = p.b.toInt();
          }
        }
      } else {
        int idx = 0;
        for (int y = 0; y < targetH; y++) {
          for (int x = 0; x < targetW; x++) {
            final p = canvas.getPixel(x, y);
            bytes[idx++] = p.r.toInt();
            bytes[idx++] = p.g.toInt();
            bytes[idx++] = p.b.toInt();
          }
        }
      }
      inputPayload = bytes.buffer;
    } else {
      final floats = Float32List(1 * targetH * targetW * 3);
      if (inputChannelsFirst) {
        final plane = targetH * targetW;
        for (int y = 0; y < targetH; y++) {
          for (int x = 0; x < targetW; x++) {
            final p = canvas.getPixel(x, y);
            final i = y * targetW + x;
            floats[i] = p.r / 255.0;
            floats[plane + i] = p.g / 255.0;
            floats[2 * plane + i] = p.b / 255.0;
          }
        }
      } else {
        int idx = 0;
        for (int y = 0; y < targetH; y++) {
          for (int x = 0; x < targetW; x++) {
            final p = canvas.getPixel(x, y);
            floats[idx++] = p.r / 255.0;
            floats[idx++] = p.g / 255.0;
            floats[idx++] = p.b / 255.0;
          }
        }
      }
      inputPayload = floats.buffer;
    }

    final outputTensor = _interpreter!.getOutputTensor(0);
    final outShape = outputTensor.shape; // e.g. [1, 84, 2100]
    final numOutputs = outShape.reduce((a, b) => a * b);
    final List<double> outputValues;

    if (outputTensor.type == TensorType.uint8) {
      final outBytes = Uint8List(numOutputs);
      _interpreter!.run(inputPayload, outBytes.buffer);
      final qParams = outputTensor.params;
      final qScale = qParams.scale != 0.0 ? qParams.scale : (1.0 / 255.0);
      final qZp = qParams.zeroPoint;
      outputValues = List<double>.generate(numOutputs, (i) => (outBytes[i] - qZp) * qScale);
    } else if (outputTensor.type == TensorType.int8) {
      final outInt8 = Int8List(numOutputs);
      _interpreter!.run(inputPayload, outInt8.buffer);
      final qParams = outputTensor.params;
      final qScale = qParams.scale != 0.0 ? qParams.scale : (1.0 / 128.0);
      final qZp = qParams.zeroPoint;
      outputValues = List<double>.generate(numOutputs, (i) => (outInt8[i] - qZp) * qScale);
    } else {
      final outFloats = Float32List(numOutputs);
      _interpreter!.run(inputPayload, outFloats.buffer);
      outputValues = outFloats;
    }

    final dets = decodeYoloOutput(
      outputFlat: outputValues,
      outputShape: outShape,
      labels: _labels.isNotEmpty ? _labels : _defaultCocoLabels,
      padX: padX,
      padY: padY,
      scaledWidth: newW.toDouble(),
      scaledHeight: newH.toDouble(),
      modelInputSize: math.max(targetW, targetH).toDouble(),
    );
    debugPrint('[ON-DEVICE YOLO][$tag] ${dets.length} det(s)');
    return dets;
  }

  /// Decodes raw YOLOv8 TFLite output tensor ([1, 84, N] or [1, N, 84]) with NMS.
  static List<Detection> decodeYoloOutput({
    required List<double> outputFlat,
    required List<int> outputShape,
    required List<String> labels,
    int padX = 0,
    int padY = 0,
    double scaledWidth = 320.0,
    double scaledHeight = 320.0,
    double modelInputSize = 320.0,
    double confThreshold = defaultConfThreshold,
    double iouThreshold = defaultIouThreshold,
  }) {
    if (outputShape.length != 3) return [];
    final dim1 = outputShape[1];
    final dim2 = outputShape[2];
    final int expectedChannels = labels.length + 4;
    final bool channelsFirst =
        (dim1 == expectedChannels && dim2 != expectedChannels) ||
            (dim2 != expectedChannels && dim1 < dim2); // [1, 84, 2100]
    final int numChannels = channelsFirst ? dim1 : dim2;
    final int numAnchors = channelsFirst ? dim2 : dim1;
    final int numClasses = numChannels - 4;
    if (numClasses <= 0 || numAnchors <= 0) return [];

    double at(int c, int a) {
      return channelsFirst
          ? outputFlat[c * numAnchors + a]
          : outputFlat[a * numChannels + c];
    }

    final List<Detection> candidates = [];
    for (int a = 0; a < numAnchors; a++) {
      double maxScore = 0.0;
      int bestClass = -1;
      for (int c = 0; c < numClasses; c++) {
        final s = at(4 + c, a);
        if (s > maxScore) {
          maxScore = s;
          bestClass = c;
        }
      }
      if (maxScore < confThreshold || bestClass < 0) continue;

      double cx = at(0, a);
      double cy = at(1, a);
      double w = at(2, a);
      double h = at(3, a);

      // Handle normalized [0..1] vs pixel [0..modelInputSize] outputs
      if (cx <= 1.5 && cy <= 1.5 && w <= 1.5 && h <= 1.5) {
        cx *= modelInputSize;
        cy *= modelInputSize;
        w *= modelInputSize;
        h *= modelInputSize;
      }

      final x1 = ((cx - w / 2.0) - padX) / scaledWidth;
      final y1 = ((cy - h / 2.0) - padY) / scaledHeight;
      final x2 = ((cx + w / 2.0) - padX) / scaledWidth;
      final y2 = ((cy + h / 2.0) - padY) / scaledHeight;

      final left = x1.clamp(0.0, 1.0);
      final top = y1.clamp(0.0, 1.0);
      final right = x2.clamp(0.0, 1.0);
      final bottom = y2.clamp(0.0, 1.0);
      if (right <= left || bottom <= top) continue;

      final label = bestClass < labels.length ? labels[bestClass] : 'object_$bestClass';
      candidates.add(
        Detection(
          label: label,
          confidence: double.parse(maxScore.toStringAsFixed(2)),
          boundingBox: BoundingBox(
            left: double.parse(left.toStringAsFixed(3)),
            top: double.parse(top.toStringAsFixed(3)),
            right: double.parse(right.toStringAsFixed(3)),
            bottom: double.parse(bottom.toStringAsFixed(3)),
          ),
        ),
      );
    }

    return _nonMaxSuppression(candidates, iouThreshold);
  }

  static List<Detection> _nonMaxSuppression(List<Detection> detections, double iouThreshold) {
    final sorted = List<Detection>.from(detections)
      ..sort((a, b) => b.confidence.compareTo(a.confidence));
    final List<Detection> kept = [];

    for (final det in sorted) {
      bool suppress = false;
      for (final prev in kept) {
        final iou = _iou(prev.boundingBox, det.boundingBox);
        if ((prev.label == det.label && iou > iouThreshold) || iou > 0.78) {
          suppress = true;
          break;
        }
      }
      if (!suppress) {
        kept.add(det);
        if (kept.length >= 25) break;
      }
    }
    return kept;
  }

  static double _iou(BoundingBox a, BoundingBox b) {
    final interLeft = math.max(a.left, b.left);
    final interTop = math.max(a.top, b.top);
    final interRight = math.min(a.right, b.right);
    final interBottom = math.min(a.bottom, b.bottom);
    final interW = math.max(0.0, interRight - interLeft);
    final interH = math.max(0.0, interBottom - interTop);
    final interArea = interW * interH;
    if (interArea <= 0.0) return 0.0;
    final areaA = (a.right - a.left) * (a.bottom - a.top);
    final areaB = (b.right - b.left) * (b.bottom - b.top);
    final union = areaA + areaB - interArea;
    return union > 0.0 ? interArea / union : 0.0;
  }

  @override
  void dispose() {
    _interpreter?.close();
    _interpreter = null;
    _isInitialized = false;
  }

  static const List<String> _defaultCocoLabels = [
    'person', 'bicycle', 'car', 'motorcycle', 'airplane', 'bus', 'train', 'truck', 'boat',
    'traffic light', 'fire hydrant', 'stop sign', 'parking meter', 'bench', 'bird', 'cat',
    'dog', 'horse', 'sheep', 'cow', 'elephant', 'bear', 'zebra', 'giraffe', 'backpack',
    'umbrella', 'handbag', 'tie', 'suitcase', 'frisbee', 'skis', 'snowboard', 'sports ball',
    'kite', 'baseball bat', 'baseball glove', 'skateboard', 'surfboard', 'tennis racket',
    'bottle', 'wine glass', 'cup', 'fork', 'knife', 'spoon', 'bowl', 'banana', 'apple',
    'sandwich', 'orange', 'broccoli', 'carrot', 'hot dog', 'pizza', 'donut', 'cake', 'chair',
    'couch', 'potted plant', 'bed', 'dining table', 'toilet', 'tv', 'laptop', 'mouse',
    'remote', 'keyboard', 'cell phone', 'microwave', 'oven', 'toaster', 'sink',
    'refrigerator', 'book', 'clock', 'vase', 'scissors', 'teddy bear', 'hair drier',
    'toothbrush',
  ];
}
