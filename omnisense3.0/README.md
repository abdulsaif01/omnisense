# OmniSense v3.0: Multimodal AI Indoor Visual Assistant

[![Flutter](https://img.shields.io/badge/Framework-Flutter%203.47-blue.svg)](https://flutter.dev)
[![Android](https://img.shields.io/badge/Platform-Android%20API%2021%2B-green.svg)](https://developer.android.com)
[![License](https://img.shields.io/badge/License-Apache%202.0-blue.svg)](../LICENSE)

---

## 1. Abstract
OmniSense is a voice-first, accessible, multimodal indoor visual assistant designed for visually impaired users. Combining lightweight on-device perception (`yolov8n_320.tflite`, Google ML Kit OCR, 64-D visual embeddings, ambient lighting/color analysis) with a confidence-aware 16-intent machine learning router and optional FastAPI backend, OmniSense runs end-to-end on Android without proprietary cloud generative models.

---

## 2. Implemented Capabilities

- [x] **Android Foundation & Voice UX:** Camera auto-start, frame quality checks, native Android `SpeechRecognizer` bridge, TalkBack semantics, haptic/TTS feedback, and speech controls (`"Repeat"`, `"Say that again"`, `"Slower"`, `"Faster"`).
- [x] **Intent Classification ML System:** 800-sample 16-class dataset (`ml/datasets/generate_dataset.py`), TF-IDF + Logistic Regression (`ml/training/train_intent_models.py`, Test Acc `0.9083`, Macro F1 `0.9164`), and conversational disambiguation.
- [x] **Adaptive Multimodal Routing:** Calibrated `HIGH` / `MEDIUM` / `LOW` confidence routing with task-continuation handling and fast 2s offline fallback.
- [x] **On-Device Object Detection & Spatial Reasoning:** `yolov8n_320.tflite` with `ByteBuffer` execution, EXIF orientation baking, area-averaged downscaling, 65% center-crop fallback, 9-region spatial grid localization, proximity labels, counting, and obstacle hazard prioritization.
- [x] **Ambient Lighting & Dominant Color Check:** Deterministic brightness (`dark` to `brightly lit`) and center HSV color estimation.
- [x] **Document & OCR Intelligence:** ML Kit OCR + weighted classification across medicine labels, receipts/bills, nutrition/food labels, and general documents.
- [x] **Visual Memory & Embeddings:** Local SQLite database + 64-D hue/luminance/edge/opponent-color embeddings and synonym-aware object retrieval.
- [x] **Expiry, Change Detection & Task State Machine:** Calendar-safe date parsing, local notification scheduling, baseline comparison, and multi-step guided search/routine workflows.

---

## 3. Setup & Building

### Prerequisites
- Flutter SDK (Java 17, Android SDK)
- Python 3.12+ (for backend / ML training)

### Flutter App
```bash
flutter pub get
flutter analyze --no-pub
flutter test --no-pub
flutter build apk --release
```

### FastAPI Backend
```bash
cd backend
pip install -r requirements.txt
uvicorn main:app --host 0.0.0.0 --port 8000
```

---

## 4. Model Notes
Detailed model evaluation and license tracking can be viewed in [docs/model_selection.md](docs/model_selection.md).
