# OmniSense — ML Model Training & Experiment Pipeline

## Directory Structure
- `datasets/`: Dataset collections (Intent CSVs, Document OCR benchmarks, Image samples).
- `preprocessing/`: TF-IDF vectorizers, text cleaning, image cropping utilities.
- `training/`: Training scripts for Intent Classifier (Logistic Regression, Linear SVM, Neural baseline).
- `evaluation/`: Evaluation metrics (Confusion matrix generator, F1, latency logger).
- `models/`: Exported on-device models (.tflite, .json, .onnx).
