import 'package:flutter/services.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/widgets.dart';

class AccessibilityUtils {
  /// Trigger haptic feedback for user interaction (push to talk, state changes)
  static Future<void> triggerHapticSuccess() async {
    await HapticFeedback.mediumImpact();
  }

  static Future<void> triggerHapticStart() async {
    await HapticFeedback.selectionClick();
  }

  static Future<void> triggerHapticError() async {
    await HapticFeedback.heavyImpact();
  }

  /// Announce message to accessibility screen reader (TalkBack)
  static Future<void> announceToScreenReader(String message) async {
    await SemanticsService.sendAnnouncement(
      View.of(WidgetsBinding.instance.rootElement!),
      message,
      TextDirection.ltr,
    );
  }
}
