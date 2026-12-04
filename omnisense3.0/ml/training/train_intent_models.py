"""
OmniSense Research ML Model Training Pipeline
Trains Baseline (Rule-Based), Model 1 (TF-IDF + Logistic Regression), and Model 2 (TF-IDF + Linear SVM).
Tunes hyperparameters on Validation split, evaluates Accuracy/F1/Latency on held-out Test split,
and exports JSON runtime model for Android Dart & Python FastAPI execution.
"""

import json
import os
import time
import numpy as np
import pandas as pd
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import seaborn as sns
from sklearn.model_selection import train_test_split
from sklearn.feature_extraction.text import TfidfVectorizer
from sklearn.linear_model import LogisticRegression
from sklearn.svm import LinearSVC
from sklearn.calibration import CalibratedClassifierCV
from sklearn.metrics import accuracy_score, precision_recall_fscore_support, confusion_matrix

SEED = 42
np.random.seed(SEED)


def rule_based_classifier(text):
    text_lower = text.lower()
    if any(k in text_lower for k in ["what is in front", "describe", "room look like", "overview of my surroundings"]):
        return "SCENE_DESCRIPTION"
    if any(k in text_lower for k in ["where is my", "is there a", "how many", "can you see", "find my"]):
        return "OBJECT_IDENTIFICATION"
    if any(k in text_lower for k in ["read this paper", "document say", "printed text", "scan and read"]):
        return "DOCUMENT_READING"
    if any(k in text_lower for k in ["medicine", "dosage", "prescription", "pill", "tablet", "drops"]):
        return "MEDICINE_READING"
    if any(k in text_lower for k in ["ingredients", "calories", "food label", "allergens", "nutrition"]):
        return "FOOD_LABEL_READING"
    if any(k in text_lower for k in ["total amount", "receipt", "bill total", "invoice", "how much did i spend"]):
        return "BILL_READING"
    if any(k in text_lower for k in ["remember this", "save this", "store this"]):
        return "MEMORY_STORE"
    if any(k in text_lower for k in ["where did i keep", "where were my", "last seen"]):
        return "MEMORY_RETRIEVE"
    if any(k in text_lower for k in ["expire", "expiration", "best before"]):
        return "EXPIRY_QUERY"
    if any(k in text_lower for k in ["obstacle", "hazard", "trip", "spill", "clear path"]):
        return "HAZARD_QUERY"
    if any(k in text_lower for k in ["change", "moved", "missing", "different"]):
        return "CHANGE_DETECTION"
    if any(k in text_lower for k in ["help me find", "guide me", "task assistance"]):
        return "TASK_ASSISTANCE"
    if any(k in text_lower for k in ["routine", "morning scan", "daily check"]):
        return "ROUTINE_QUERY"
    if any(k in text_lower for k in ["capabilities", "how does omnisense work", "what can you do"]):
        return "GENERAL_QUERY"
    if any(k in text_lower for k in ["stop speaking", "repeat", "volume", "pause"]):
        return "APP_CONTROL"
    if any(k in text_lower for k in ["clear my saved", "delete all", "privacy", "wipe"]):
        return "PRIVACY_REQUEST"
    return "GENERAL_QUERY"


def main():
    print("=== OmniSense ML Intent Model Training ===")
    os.makedirs("experiments/intent", exist_ok=True)
    os.makedirs("assets/models", exist_ok=True)

    df = pd.read_csv("ml/datasets/intent_dataset.csv")

    # 70% Train, 15% Val, 15% Test Stratified Split
    X_train_val, X_test, y_train_val, y_test = train_test_split(
        df["text"], df["intent"], test_size=0.15, random_state=SEED, stratify=df["intent"]
    )
    X_train, X_val, y_train, y_val = train_test_split(
        X_train_val, y_train_val, test_size=0.1765, random_state=SEED, stratify=y_train_val
    )

    print(f"Dataset Split: Train={len(X_train)} (70%), Val={len(X_val)} (15%), Test={len(X_test)} (15%)")

    # Word unigrams + bigrams TF-IDF (exact match with OnDeviceIntentClassifier & IntentClassifierService, including 1-char words like 'i' and 'a')
    vectorizer = TfidfVectorizer(
        ngram_range=(1, 2),
        max_features=5000,
        lowercase=True,
        min_df=1,
        token_pattern=r"(?u)\b\w+\b",
    )
    X_train_tfidf = vectorizer.fit_transform(X_train)
    X_val_tfidf = vectorizer.transform(X_val)
    X_test_tfidf = vectorizer.transform(X_test)

    # Tune regularization C on validation split
    best_c = 5.0
    best_val_acc = -1.0
    for c_cand in [2.0, 5.0, 8.0, 12.0, 18.0, 25.0]:
        cand_clf = LogisticRegression(C=c_cand, max_iter=1500, random_state=SEED)
        cand_clf.fit(X_train_tfidf, y_train)
        val_acc = accuracy_score(y_val, cand_clf.predict(X_val_tfidf))
        if val_acc > best_val_acc:
            best_val_acc = val_acc
            best_c = c_cand
    print(f"Selected LogisticRegression C={best_c} (Validation Accuracy={best_val_acc:.4f})")

    # 1. Baseline: Rule-Based
    start_time = time.time()
    y_pred_baseline = [rule_based_classifier(t) for t in X_test]
    baseline_latency = (time.time() - start_time) / len(X_test) * 1000
    acc_baseline = accuracy_score(y_test, y_pred_baseline)
    prec_b, rec_b, f1_b, _ = precision_recall_fscore_support(y_test, y_pred_baseline, average="macro", zero_division=0)

    # 2. Model 1: TF-IDF + Logistic Regression
    clf_logreg = LogisticRegression(C=best_c, max_iter=1000, random_state=SEED)
    clf_logreg.fit(X_train_tfidf, y_train)

    start_time = time.time()
    y_pred_logreg = clf_logreg.predict(X_test_tfidf)
    logreg_latency = (time.time() - start_time) / len(X_test) * 1000
    acc_logreg = accuracy_score(y_test, y_pred_logreg)
    prec_lr, rec_lr, f1_lr, _ = precision_recall_fscore_support(y_test, y_pred_logreg, average="macro", zero_division=0)

    # 3. Model 2: TF-IDF + Calibrated Linear SVM
    base_svm = LinearSVC(C=1.5, random_state=SEED)
    clf_svm = CalibratedClassifierCV(estimator=base_svm, cv=3)
    clf_svm.fit(X_train_tfidf, y_train)

    start_time = time.time()
    y_pred_svm = clf_svm.predict(X_test_tfidf)
    svm_latency = (time.time() - start_time) / len(X_test) * 1000
    acc_svm = accuracy_score(y_test, y_pred_svm)
    prec_svm, rec_svm, f1_svm, _ = precision_recall_fscore_support(y_test, y_pred_svm, average="macro", zero_division=0)

    results_summary = [
        {"Model": "Baseline (Rule-Based)", "Accuracy": acc_baseline, "Precision": prec_b, "Recall": rec_b, "Macro F1": f1_b, "Latency (ms)": baseline_latency},
        {"Model": "Model 1 (TF-IDF + LogReg)", "Accuracy": acc_logreg, "Precision": prec_lr, "Recall": rec_lr, "Macro F1": f1_lr, "Latency (ms)": logreg_latency},
        {"Model": "Model 2 (TF-IDF + Linear SVM)", "Accuracy": acc_svm, "Precision": prec_svm, "Recall": rec_svm, "Macro F1": f1_svm, "Latency (ms)": svm_latency},
    ]

    results_df = pd.DataFrame(results_summary)
    print("\n=== Experimental Intent Classifier Benchmark Results ===")
    print(results_df.to_string(index=False))
    results_df.to_csv("experiments/intent/intent_model_comparison.csv", index=False)

    # Plot Confusion Matrix for Model 1
    labels = sorted(list(df["intent"].unique()))
    cm = confusion_matrix(y_test, y_pred_logreg, labels=labels)
    plt.figure(figsize=(12, 10))
    sns.heatmap(cm, annot=True, fmt="d", xticklabels=labels, yticklabels=labels, cmap="Blues")
    plt.title("Confusion Matrix — TF-IDF + Logistic Regression Intent Classifier")
    plt.xlabel("Predicted Intent")
    plt.ylabel("Ground Truth Intent")
    plt.xticks(rotation=45, ha="right")
    plt.tight_layout()
    plt.savefig("experiments/intent/confusion_matrix_logreg.png")
    plt.close()

    # Export Model Coefficients & Vocabulary for On-Device Dart & Backend Execution
    vocab = {str(k): int(v) for k, v in vectorizer.vocabulary_.items()}
    classes = [str(c) for c in clf_logreg.classes_]
    coefs = clf_logreg.coef_.tolist()
    intercepts = clf_logreg.intercept_.tolist()
    idf = vectorizer.idf_.tolist()

    export_payload = {
        "architecture": "TF-IDF + Logistic Regression",
        "vocabulary": vocab,
        "idf": idf,
        "classes": classes,
        "coefficients": coefs,
        "intercepts": intercepts,
        "thresholds": {
            "high": 0.80,
            "low": 0.45,
        },
    }

    with open("assets/models/intent_model.json", "w", encoding="utf-8") as f:
        json.dump(export_payload, f, indent=2)

    print("\nSaved trained model weights to assets/models/intent_model.json")
    print("Saved experiment benchmarks to experiments/intent/intent_model_comparison.csv")


if __name__ == "__main__":
    main()
