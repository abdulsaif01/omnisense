import 'package:flutter/material.dart';
import '../../core/accessibility/accessibility_utils.dart';

enum MicState { idle, listening, processing, generatingResponse, speaking, error }

class AccessibleMicButton extends StatelessWidget {
  final MicState state;
  final VoidCallback onPressed;
  final String statusText;

  const AccessibleMicButton({
    super.key,
    required this.state,
    required this.onPressed,
    required this.statusText,
  });

  Color _getButtonColor() {
    switch (state) {
      case MicState.idle:
        return const Color(0xFF00E676); // Accessible High Contrast Green
      case MicState.listening:
        return const Color(0xFFFF3D00); // Pulse Red
      case MicState.processing:
        return const Color(0xFFFFEA00); // Amber Yellow
      case MicState.generatingResponse:
        return const Color(0xFFAA00FF); // Purple Accent
      case MicState.speaking:
        return const Color(0xFF00B0FF); // Electric Cyan
      case MicState.error:
        return const Color(0xFFD50000); // Deep Warning Red
    }
  }

  IconData _getIconData() {
    switch (state) {
      case MicState.idle:
        return Icons.mic;
      case MicState.listening:
        return Icons.graphic_eq;
      case MicState.processing:
        return Icons.hourglass_top;
      case MicState.generatingResponse:
        return Icons.psychology;
      case MicState.speaking:
        return Icons.volume_up;
      case MicState.error:
        return Icons.error_outline;
    }
  }

  String _getAccessibilityHint() {
    switch (state) {
      case MicState.idle:
        return 'Double tap to start speaking your indoor query to OmniSense.';
      case MicState.listening:
        return 'Listening in progress. Tap to finish or pause.';
      case MicState.processing:
        return 'OmniSense is analyzing frame and query.';
      case MicState.generatingResponse:
        return 'OmniSense is synthesizing response.';
      case MicState.speaking:
        return 'OmniSense is speaking the response. Tap to stop.';
      case MicState.error:
        return 'An error occurred. Tap to return to idle.';
    }
  }

  @override
  Widget build(BuildContext context) {
    final color = _getButtonColor();
    final isDarkText = state == MicState.processing || state == MicState.idle;

    return Semantics(
      button: true,
      enabled: true,
      label: 'Microphone Control Button. Current state: ${state.name}. $statusText',
      hint: _getAccessibilityHint(),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: () {
            AccessibilityUtils.triggerHapticStart();
            onPressed();
          },
          borderRadius: BorderRadius.circular(100),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 300),
            width: 220,
            height: 220,
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
              boxShadow: [
                BoxShadow(
                  color: color.withValues(alpha: 0.5),
                  blurRadius: 28,
                  spreadRadius: 8,
                )
              ],
              border: Border.all(color: Colors.white, width: 4),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  _getIconData(),
                  size: 80,
                  color: isDarkText ? Colors.black : Colors.white,
                ),
                const SizedBox(height: 8),
                Text(
                  state.name.toUpperCase(),
                  style: TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.bold,
                    letterSpacing: 1.5,
                    color: isDarkText ? Colors.black : Colors.white,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
