import 'package:permission_handler/permission_handler.dart';

enum MicrophonePermissionOutcome { granted, denied, permanentlyDenied }

class PermissionService {
  /// Request Camera, Microphone, and Notification permissions
  static Future<Map<Permission, PermissionStatus>> requestInitialPermissions() async {
    final statuses = await [
      Permission.camera,
      Permission.microphone,
      Permission.notification,
    ].request();

    return statuses;
  }

  /// Ensures microphone permission is granted before opening voice capture.
  static Future<MicrophonePermissionOutcome> ensureMicrophonePermission() async {
    try {
      var status = await Permission.microphone.status;
      if (status.isGranted) {
        return MicrophonePermissionOutcome.granted;
      }
      if (status.isPermanentlyDenied || status.isRestricted) {
        return MicrophonePermissionOutcome.permanentlyDenied;
      }

      status = await Permission.microphone.request();
      if (status.isGranted) {
        return MicrophonePermissionOutcome.granted;
      }
      if (status.isPermanentlyDenied || status.isRestricted) {
        return MicrophonePermissionOutcome.permanentlyDenied;
      }
      return MicrophonePermissionOutcome.denied;
    } catch (_) {
      return MicrophonePermissionOutcome.denied;
    }
  }

  static Future<bool> hasCameraPermission() async {
    return await Permission.camera.status == PermissionStatus.granted;
  }

  static Future<bool> hasMicrophonePermission() async {
    return await Permission.microphone.status == PermissionStatus.granted;
  }

  static Future<bool> hasNotificationPermission() async {
    return await Permission.notification.status == PermissionStatus.granted;
  }
}
