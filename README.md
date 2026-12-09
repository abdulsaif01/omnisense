# OmniSense: A Multimodal AI-Based Indoor Visual Assistant for Visually Impaired Users

[![Target Platform](https://img.shields.io/badge/Platform-Android_Flutter-blue.svg)](https://flutter.dev)
[![On-Device Vision](https://img.shields.io/badge/Vision-YOLOv8n_TFLite_%2B_ML_Kit_OCR-green.svg)](https://www.tensorflow.org/lite)
[![Privacy First](https://img.shields.io/badge/Privacy-Offline_SQLite-orange.svg)](https://sqlite.org)

**OmniSense** is an open-source, local-first multimodal indoor visual assistant for visually impaired users. Built around **Confidence-Aware Adaptive Multimodal Routing**, OmniSense combines an on-device Flutter Android client (`omnisense3.0/`) with an optional local FastAPI inference backend (`omnisense3.0/backend/`).

When the backend is offline or unreachable, the app executes the full perception, reasoning, and memory pipeline on-device using TensorFlow Lite (`yolov8n_320.tflite`), Google ML Kit Text Recognition, deterministic spatial reasoning, 64-D visual embeddings, and SQLite persistence.

---

## 1. Repository Structure

```text
omnisense/
├── omnisense3.0/               # Active v3.0 Flutter app, FastAPI backend, ML & tests
│   ├── lib/                    # On-device UI, orchestrator, TFLite detector, OCR, memory, tasks
│   ├── backend/                # FastAPI server (main.py + modular services/)
│   ├── assets/models/          # intent_model.json, yolov8n_320.tflite, coco_labels.txt
│   ├── ml/                     # Intent dataset generator (800 samples) & TF-IDF training scripts
│   └── test/                   # Flutter unit & widget test suites
├── omnisense2.0/               # Legacy v2.0 baseline implementation
├── experiments/                # Standalone intent & OCR evaluation scripts
├── .github/workflows/deploy.yml# GitHub Actions CI (pub get, flutter test, release APK)
└── Dockerfile                  # Containerized FastAPI v3.0 backend
```

---

## 2. Core Features (v3.0)

1. **Confidence-Aware Adaptive Routing (16 Intents)**
   - Classes: `SCENE_DESCRIPTION`, `OBJECT_IDENTIFICATION`, `DOCUMENT_READING`, `MEDICINE_READING`, `FOOD_LABEL_READING`, `BILL_READING`, `MEMORY_STORE`, `MEMORY_RETRIEVE`, `EXPIRY_QUERY`, `HAZARD_QUERY`, `CHANGE_DETECTION`, `TASK_ASSISTANCE`, `ROUTINE_QUERY`, `GENERAL_QUERY`, `PRIVACY_REQUEST`, `APP_CONTROL`.
   - Calibrated thresholds (`HIGH >= 0.80`, `MEDIUM >= 0.45`, `LOW < 0.45`) with conversational disambiguation and clarification prompts.
2. **On-Device & Backend Object Detection + Spatial Reasoning**
   - `MobileObjectDetector` runs `yolov8n_320.tflite` (`ByteBuffer` I/O, EXIF orientation baking, area-averaged resize, 80 COCO classes, cross-class NMS, and a 65% center-crop second pass when full-frame yields no detections).
   - 9-region spatial grid descriptions (`upper-left` through `lower-right`), bounding-box proximity cues (`very close`, `within reach`, `further back`), synonym matching, counting (`"How many ...?"`), and path hazard prioritization.
3. **Ambient Lighting & Color Perception**
   - Answers `"Is the light on?"`, `"Is it dark?"`, and `"What color is this?"` directly from frame luminance and center-region HSV analysis alongside any detected objects.
4. **OCR & Document Intelligence**
   - Weighted classification across Medicine labels, Receipts/Bills, Nutrition/Food Labels, and General Documents, extracting medicine dosage, expiry dates, allergens, and receipt totals.
5. **Visual Personal Object Memory & Expiry Tracking**
   - Local SQLite persistence (`LocalDatabaseHelper`) with 64-D luminance/hue/edge/color-grid embeddings, synonym-aware retrieval (`"Where did I keep my keys?"`), voice confirmation for expiry dates, and scheduled local reminders (7 days, 1 day, expiry day).
6. **Temporal Change Detection & Multi-Step Task Guidance**
   - Baseline saving/updating and object-level movement comparison, plus guided multi-step find/scan/routine workflows (`"Help me find my phone"`, `"I found it"`).
7. **Accessibility-First Voice & UI Controls**
   - Native Android `SpeechRecognizer` bridge, TalkBack semantics, haptic feedback, quick-action chips, manual typed query dialog, and instant speech controls (`"Repeat"`, `"Say that again"`, `"Slower"`, `"Faster"`, `"Stop"`).

---

## 3. Intent Model & Evaluation Metrics

Training pipeline in `omnisense3.0/ml/training/train_intent_models.py` on the deduplicated 800-sample, 16-class intent dataset (`omnisense3.0/ml/datasets/intent_dataset.csv`):

| Metric | Score |
| :--- | :---: |
| **Validation Accuracy** | **0.9174** |
| **Test Accuracy** | **0.9083** |
| **Macro F1-Score** | **0.9164** |

---

## 4. Setup, Testing & Deployment

### Flutter Mobile App (`omnisense3.0`)
```bash
cd omnisense3.0
flutter pub get
flutter analyze --no-pub
flutter test --no-pub
flutter build apk --release
```

### Local FastAPI Backend
```bash
cd omnisense3.0/backend
pip install -r requirements.txt
uvicorn main:app --host 0.0.0.0 --port 8000
```

Or via Docker from the repository root:
```bash
docker build -t omnisense-backend .
docker run -p 8080:8080 omnisense-backend
```

### Privacy & Safety Commitments
1. **Local-First Execution:** Works standalone offline on-device or against your self-hosted LAN backend without external cloud VLMs.
2. **Non-Hallucinating Outputs:** Reports explicit uncertainty or low confidence instead of fabricating unseen objects or text.
3. **Instant Data Wipe:** Clears stored visual memories and medicine expiry records via voice privacy commands.
