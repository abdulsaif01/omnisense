import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter_tts/flutter_tts.dart';

abstract class TextToSpeechService {
  Future<void> initialize();
  Future<void> speak(String text);
  Future<void> stop();
  Future<void> setSpeechRate(double rate);
  Future<void> setVolume(double volume);
  Future<void> setPitch(double pitch);
  void dispose();
}

class AndroidTextToSpeechService implements TextToSpeechService {
  final FlutterTts _tts = FlutterTts();
  bool _isInitialized = false;

  @override
  Future<void> initialize() async {
    if (_isInitialized) return;
    try {
      debugPrint('[TTS] Initializing Text-To-Speech engine...');
      await _tts.setLanguage("en-US");
      await _tts.setSpeechRate(0.5);
      await _tts.setVolume(1.0);
      await _tts.setPitch(1.0);
      await _tts.awaitSpeakCompletion(true);
      _isInitialized = true;
      debugPrint('[TTS] Engine initialized successfully');
    } catch (e) {
      debugPrint('[TTS ERROR] Engine initialization failed: $e');
      _isInitialized = false;
    }
  }

  @override
  Future<void> speak(String text) async {
    if (!_isInitialized) await initialize();
    if (text.trim().isEmpty) return;

    debugPrint('[TTS] Speaking response: "$text"');
    try {
      await _tts.stop();
      // Add safety timeout of 8 seconds for TTS playback so it never hangs state machine
      await _tts.speak(text).timeout(
        const Duration(seconds: 8),
        onTimeout: () {
          debugPrint('[TTS ERROR] Playback timed out after 8s, continuing state transition.');
        },
      );
      debugPrint('[TTS] Playback completed');
    } catch (e) {
      debugPrint('[TTS ERROR] Speech playback exception: $e');
    }
  }

  @override
  Future<void> stop() async {
    try {
      debugPrint('[TTS] Stopping active audio playback');
      await _tts.stop();
    } catch (e) {
      debugPrint('[TTS ERROR] Error stopping audio: $e');
    }
  }

  @override
  Future<void> setSpeechRate(double rate) async {
    await _tts.setSpeechRate(rate);
  }

  @override
  Future<void> setVolume(double volume) async {
    await _tts.setVolume(volume);
  }

  @override
  Future<void> setPitch(double pitch) async {
    await _tts.setPitch(pitch);
  }

  @override
  void dispose() {
    _tts.stop();
  }
}

