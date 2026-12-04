import 'dart:typed_data';
import 'package:camera/camera.dart';
import '../../core/utilities/image_quality.dart';

class CapturedFrame {
  final XFile? imageFile;
  final Uint8List bytes;
  final int width;
  final int height;
  final DateTime timestamp;
  final ImageQualityResult qualityResult;

  CapturedFrame({
    this.imageFile,
    required this.bytes,
    required this.width,
    required this.height,
    required this.timestamp,
    required this.qualityResult,
  });
}

abstract class CameraService {
  Future<void> initialize();
  CameraController? get controller;
  bool get isInitialized;
  Future<CapturedFrame?> captureCurrentFrame();
  void dispose();
}

class AndroidCameraService implements CameraService {
  CameraController? _controller;
  List<CameraDescription> _cameras = [];
  bool _isInitialized = false;
  bool _isCapturing = false;

  @override
  CameraController? get controller => _controller;

  @override
  bool get isInitialized => _isInitialized && _controller != null && _controller!.value.isInitialized;

  @override
  Future<void> initialize() async {
    if (_isInitialized) return;

    try {
      _cameras = await availableCameras();
      if (_cameras.isEmpty) {
        throw Exception('No cameras available on this device.');
      }

      // Automatically select rear camera per Section 4 requirement
      final rearCamera = _cameras.firstWhere(
        (cam) => cam.lensDirection == CameraLensDirection.back,
        orElse: () => _cameras.first,
      );

      _controller = CameraController(
        rearCamera,
        ResolutionPreset.medium,
        enableAudio: false,
        imageFormatGroup: ImageFormatGroup.yuv420,
      );

      await _controller!.initialize();
      _isInitialized = true;
    } catch (e) {
      _isInitialized = false;
      rethrow;
    }
  }

  @override
  Future<CapturedFrame?> captureCurrentFrame() async {
    if (!isInitialized) {
      print('[CAMERA ERROR] Cannot capture frame: Camera is not initialized.');
      return null;
    }

    if (_isCapturing || (_controller != null && _controller!.value.isTakingPicture)) {
      print('[CAMERA WARNING] Capture operation already in progress. Waiting...');
      await Future.delayed(const Duration(milliseconds: 200));
      if (_isCapturing) return null;
    }

    _isCapturing = true;

    try {
      final now = DateTime.now();
      final XFile imageFile = await _controller!.takePicture();
      final Uint8List bytes = await imageFile.readAsBytes();

      print('[CAMERA] Successfully captured frame: ${bytes.length} bytes (Path: ${imageFile.path})');

      final quality = ImageQualityChecker.evaluateFrame(
        bytes: bytes,
        width: _controller!.value.previewSize?.width.toInt() ?? 640,
        height: _controller!.value.previewSize?.height.toInt() ?? 480,
      );

      return CapturedFrame(
        imageFile: imageFile,
        bytes: bytes,
        width: _controller!.value.previewSize?.width.toInt() ?? 640,
        height: _controller!.value.previewSize?.height.toInt() ?? 480,
        timestamp: now,
        qualityResult: quality,
      );
    } catch (e) {
      print('[CAMERA EXCEPTION ERROR] takePicture failed: $e');
      return null;
    } finally {
      _isCapturing = false;
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    _isInitialized = false;
  }
}
