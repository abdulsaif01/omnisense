# OmniSense: A Multimodal AI-Based Indoor Visual Assistant for Visually Impaired Users

[![Flutter](https://img.shields.io/badge/Framework-Flutter%203.47-blue.svg)](https://flutter.dev)
[![Android](https://img.shields.io/badge/Platform-Android%20API%2021%2B-green.svg)](https://developer.android.com)
[![License](https://img.shields.io/badge/License-Apache%202.0-blue.svg)](LICENSE)

---

## 1. Abstract
OmniSense is a voice-first, accessible, multimodal indoor visual assistant designed specifically for visually impaired users. Built on a hybrid edge AI paradigm, OmniSense pairs lightweight pretrained perception models (object detection, OCR, visual embeddings) with a custom-developed, confidence-aware machine learning intent classification and adaptive routing engine. Operating primarily on-device on Android, OmniSense delivers real-time spatial guidance, document reading, visual object memory, expiry tracking, and temporal change detection without relying on proprietary cloud generative models.

---

## 2. Problem Statement
Visually impaired individuals face significant independence barriers in unfamiliar or complex indoor environments—such as locating personal items, reading medicine labels, detecting hazards, and recognizing temporal ambient changes. Existing mobile assistive tools suffer from high cloud latency, privacy vulnerabilities, reliance on internet connectivity, and rigid single-task routing. OmniSense solves these challenges through an edge-native, confidence-calibrated adaptive routing architecture.

---

## 3. Core System Architecture

```text
                     OMNISENSE
                         │
              ┌──────────┴──────────┐
              │                     │
           CAMERA              MICROPHONE
              │                     │
              ↓                     ↓
      Frame Selection          Speech-to-Text
              │                     │
              └──────────┬──────────┘
                         ↓
                 INPUT PROCESSING
                         ↓
                ML INTENT CLASSIFIER
                         ↓
                 INTENT + CONFIDENCE
                         ↓
             CONFIDENCE-AWARE ROUTER
                         │
       ┌─────────────────┼─────────────────┐
       ↓                 ↓                 ↓
 Object Detection       OCR          Visual Memory
       │                 │                 │
       ↓                 ↓                 ↓
 Scene/Spatial       Document        Personal Object
 Understanding       Understanding    Recognition
       │                 │                 │
       └─────────────────┼─────────────────┘
                         ↓
               Additional Modules
          ┌──────────────┼──────────────┐
          ↓              ↓              ↓
      Expiry         Change          Task Engine
      Engine        Detection
          └──────────────┼──────────────┘
                         ↓
                Confidence Assessment
                         ↓
                 Response Generation
                         ↓
                  Text-to-Speech
                         ↓
                  Audio Feedback
```

---

## 4. Key Contributions & Novelty
- **Hybrid AI Architecture:** Open-source perception engines integrated with custom ML intent routing.
- **Confidence-Aware Adaptive Router:** Intelligent request routing with multi-tier confidence thresholding and active perception clarification.
- **Visual Memory Engine:** SQLite + Cosine Similarity embedding search for tracking user-defined personal items.
- **Indoor Task State Machine:** Multi-step task assistance for guided search, document reading, and expiry verification.
- **Accessibility-First Design:** Full Android TalkBack compatibility, voice-first push-to-talk interaction, haptic state feedback, and high-contrast visuals.

---

## 5. Development Phases Roadmap
- [x] **Phase 1: Android Foundation & Voice UX:** Camera auto-start, frame selection pipeline, accessible mic control, haptic/TTS feedback.
- [ ] **Phase 2: Intent Classification ML System:** Dataset generation, TF-IDF + Logistic Regression/Linear SVM, confidence calibration.
- [ ] **Phase 3: Adaptive Routing Framework:** Multimodal task dispatch, medium-confidence clarification, and low-confidence fallback.
- [ ] **Phase 4: Object Detection & Spatial Reasoning:** On-device TFLite object detector with 9-region spatial grid localization.
- [ ] **Phase 5: Document & OCR Intelligence:** Structured medicine, bill, and food label parsing with preprocessed OCR.
- [ ] **Phase 6: Visual Memory & Embeddings:** Local SQLite database + MobileNet vector embeddings for object retrieval.
- [ ] **Phase 7: Expiry & Temporal Intelligence:** Date parsing, Android local notifications scheduler, change detection.
- [ ] **Phase 8: Research Evaluation & Ablation Study:** Empirical benchmark logging across baseline vs proposed ML router.

---

## 6. Android Setup & Building

### Prerequisites
- Flutter SDK 3.47+
- Android Studio / Android SDK (API 35, Min SDK 21)
- Java 17

### Building the Project
```bash
# Clone & install dependencies
flutter pub get

# Run unit tests
flutter test

# Build release APK
flutter build apk --release
```

---

## 7. Research Model Selection
Detailed model evaluation and license tracking can be viewed in [docs/model_selection.md](file:///c:/Users/saisr/OneDrive/Desktop/omnisense3.0/docs/model_selection.md).
