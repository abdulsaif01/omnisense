/// Custom Exception handling for OmniSense architecture
abstract class OmniSenseException implements Exception {
  final String message;
  final String? code;

  const OmniSenseException(this.message, {this.code});

  @override
  String toString() => 'OmniSenseException: [$code] $message';
}

class CameraPermissionException extends OmniSenseException {
  const CameraPermissionException([String message = 'Camera permission was denied.', String? code = 'PERM_CAMERA'])
      : super(message, code: code);
}

class MicrophonePermissionException extends OmniSenseException {
  const MicrophonePermissionException([String message = 'Microphone permission was denied.', String? code = 'PERM_MIC'])
      : super(message, code: code);
}

class CameraInitializationException extends OmniSenseException {
  const CameraInitializationException(super.message, {super.code = 'CAMERA_INIT_FAILED'});
}

class SpeechRecognitionException extends OmniSenseException {
  const SpeechRecognitionException(super.message, {super.code = 'SPEECH_RECOG_FAILED'});
}

class InferenceException extends OmniSenseException {
  const InferenceException(super.message, {super.code = 'INFERENCE_FAILED'});
}
