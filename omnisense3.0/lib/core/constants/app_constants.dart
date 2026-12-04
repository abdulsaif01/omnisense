/// App-wide constants for OmniSense
class AppConstants {
  static const String appName = 'OmniSense';
  static const String appTagline = 'Multimodal AI-Based Indoor Visual Assistant';

  // Audio state feedback strings
  static const String audioReady = 'OmniSense is ready.';
  static const String audioListening = 'Listening... Speak your query now.';
  static const String audioProcessing = 'Processing query...';
  static const String audioMicError = 'Microphone permission or engine error. Please try again.';
  static const String audioCameraError = 'Camera initialization failed. Please check permissions.';
  static const String audioImageLowQuality = 'The image is unclear or too dark. Please move closer to light.';

  // Centralized Network API Configuration (PC LAN Wi-Fi IPv4 Address)
  static const String pcWifiIp = '192.168.29.53';
  static const int backendPort = 8000;
  static const String defaultApiBaseUrl = 'http://$pcWifiIp:$backendPort';


  // Image Quality Thresholds
  static const double minBrightnessThreshold = 35.0; // 0-255 scale
  static const double minContrastThreshold = 20.0;
  static const double minLaplacianVarianceBlur = 80.0; // Sharpness threshold

  // Router Confidence Calibration Defaults
  static const double highConfidenceThreshold = 0.80;
  static const double lowConfidenceThreshold = 0.45;

  // Visual Memory Cosine Similarity Thresholds
  static const double personalObjectMatchThreshold = 0.78;
}

enum IntentCategory {
  sceneDescription,
  objectIdentification,
  documentReading,
  medicineReading,
  foodLabelReading,
  billReading,
  memoryStore,
  memoryRetrieve,
  expiryQuery,
  hazardQuery,
  changeDetection,
  taskAssistance,
  routineQuery,
  generalQuery,
  appControl,
  privacyRequest,
  unknown,
}

enum ImageQualityLevel { high, medium, low }
