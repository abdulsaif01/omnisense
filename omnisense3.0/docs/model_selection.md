# OmniSense — Research Model Selection Document

## 1. Overview
This document outlines the model selection analysis for **OmniSense: A Multimodal AI-Based Indoor Visual Assistant for Visually Impaired Users**. 
In accordance with our hybrid AI philosophy, perception tasks (object detection, OCR, speech processing, and visual embeddings) leverage lightweight, open-source, edge-compatible models. Our system-level intelligence (intent classification, confidence calibration, adaptive routing, visual memory, and task state machines) is developed custom-built.

---

## 2. Perception Model Selection Matrix

### A. Object Detection Candidate Evaluation
| Model Name | Source / Developer | Architecture | Input Res | Size (INT8) | Latency (Android CPU) | License | Supported Classes | Recommendation |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **MobileNetV2 SSD (LiteRT/TFLite)** | Google / TF Hub | MobileNetV2 + SSD | 300x300 | ~4.2 MB | ~18 ms | Apache 2.0 | COCO 80 indoor classes (chairs, tables, bottles, phones, keys, etc.) | **Primary Candidate** |
| **EfficientDet-Lite0** | Google AutoML | EfficientNet-Lite + BiFPN | 320x320 | ~4.4 MB | ~24 ms | Apache 2.0 | COCO 80 classes | **Secondary Benchmark** |
| **YOLOv8n-TFLite** | Ultralytics | DarkNet lightweight | 640x640 | ~6.3 MB | ~42 ms | AGPL-3.0 | COCO 80 classes | Evaluation candidate (Licensing constraints noted) |

**Decision & Rationale:** 
`MobileNetV2-SSD` and `EfficientDet-Lite0` were chosen due to their low latency (~18-24 ms), compact footprint (<5 MB INT8 quantized), and permissive Apache 2.0 open-source licensing ideal for edge Android deployment.

---

### B. Speech Recognition (Speech-to-Text)
| Candidate | Type | Latency | Offline Support | Android Native Compatibility | License | Selection Status |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| **Android Native SpeechRecognizer API (via speech_to_text)** | On-Device / System API | <150 ms | Yes (if offline language pack installed) | Native Android API | Android System standard | **Selected Primary** |
| **Vosk-Mobile TFLite** | On-Device Neural | ~220 ms | Yes | Plugin wrapper required | Apache 2.0 | Fallback On-Device |

---

### C. Text-To-Speech (Speech Synthesis)
| Candidate | Type | Latency | Language Support | License | Selection Status |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Android TextToSpeech Engine (via flutter_tts)** | On-Device System TTS | <50 ms | Multi-lingual | Android System standard | **Selected Primary** |

---

### D. Text Extraction (OCR Engine)
| Candidate | Framework | Latency | Accuracy (Document Text) | Size | License | Selection Status |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **ML Kit Text Recognition / Tesseract OCR (Mobile)** | Edge Neural OCR | ~120 ms | High on structured labels & text | ~10 MB | Apache 2.0 | **Selected Primary** |

---

### E. Visual Feature Embedding (Personal Object Memory)
| Candidate | Architecture | Output Dim | Model Size | Latency | License | Selection Status |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **MobileNetV3-Small Feature Extractor** | MobileNetV3 | 1024 / 512 vector | ~3.8 MB | ~15 ms | Apache 2.0 | **Selected Primary** |

---

## 3. Custom System Architecture Components (Developed In-House)

1. **ML Intent Classifier:** TF-IDF + Logistic Regression & Linear SVM (Baseline vs Proposed comparison).
2. **Confidence-Aware Adaptive Router:** Dynamic thresholding & active perception query system.
3. **Visual Memory Engine:** SQLite + Cosine Similarity embedding search for personal object retrieval.
4. **Expiry Intelligence & Local Notification Engine:** Structured date parsing + local Android scheduler.
5. **Indoor Hazard & Change Detection Module:** Bounding box temporal comparison & conservative safety warnings.

---

## 4. Compliance & Licensing Verification
All selected pretrained assets operate under permissive open-source licenses (**Apache 2.0** or **BSD 3-Clause**). No proprietary cloud dependencies or restricted VLMs are used as core perception engines.
