import json
import math
import re
import os
from typing import Dict, List, Tuple


class IntentClassifierService:
    def __init__(self, model_path: str = None):
        if model_path is None:
            base_dir = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
            model_path = os.path.join(base_dir, "assets", "models", "intent_model.json")

        self.is_loaded = False
        self.vocab: Dict[str, int] = {}
        self.idf: List[float] = []
        self.classes: List[str] = []
        self.coefs: List[List[float]] = []
        self.intercepts: List[float] = []
        self.high_threshold = 0.80
        self.low_threshold = 0.45
        self._load_model(model_path)

    def _load_model(self, path: str):
        try:
            if os.path.exists(path):
                with open(path, "r", encoding="utf-8") as f:
                    data = json.load(f)
                self.vocab = data.get("vocabulary", {})
                self.idf = data.get("idf", [])
                self.classes = data.get("classes", [])
                self.coefs = data.get("coefficients", [])
                self.intercepts = data.get("intercepts", [])
                thresholds = data.get("thresholds", {})
                self.high_threshold = thresholds.get("high", 0.80)
                self.low_threshold = thresholds.get("low", 0.45)
                self.is_loaded = True
                print(f"[BACKEND MODEL] Loaded intent model with {len(self.classes)} classes and {len(self.vocab)} vocab terms.")
            else:
                print(f"[BACKEND MODEL WARNING] Model path {path} not found. Using rule fallback classifier.")
        except Exception as e:
            print(f"[BACKEND MODEL ERROR] Failed to load model JSON: {e}")
            self.is_loaded = False

    def tokenize(self, text: str) -> List[str]:
        words = [w for w in re.findall(r"[a-z0-9_]+", text.lower()) if w]
        ngrams = list(words)
        for i in range(len(words) - 1):
            ngrams.append(f"{words[i]} {words[i+1]}")
        return ngrams

    def transform(self, text: str) -> List[float]:
        ngrams = self.tokenize(text)
        num_features = len(self.idf)
        if num_features == 0:
            return []

        term_counts = {}
        for term in ngrams:
            term_counts[term] = term_counts.get(term, 0) + 1

        doc_len = float(len(ngrams))
        vec = [0.0] * num_features
        if doc_len == 0:
            return vec

        for term, count in term_counts.items():
            idx = self.vocab.get(term)
            if idx is not None and idx < num_features:
                tf = count / doc_len
                vec[idx] = tf * self.idf[idx]

        norm = math.sqrt(sum(v * v for v in vec))
        if norm > 0:
            vec = [v / norm for v in vec]
        return vec

    @staticmethod
    def _disambiguate_conversational_intent(query: str, raw_label: str, prob: float) -> Tuple[str, float]:
        """Handles natural conversational phrasing across expiry, memory, medicine, OCR, and scene intents."""
        q_lower = re.sub(r"[^\w\s]", " ", query.lower()).strip()
        q_lower = re.sub(r"\s+", " ", q_lower)

        is_how_to_general = bool(re.match(
            r"^(?:how do i|how does|how can i|explain|tell me how|what features|what commands|what can you do|what can you help|what can you assist|what can omnisense|what tasks|list available|list the voice|help$)",
            q_lower,
        ))
        is_task_or_routine = bool(re.search(
            r"\b(?:help me find|help me locate|help me scan|help me check|help me align|help me navigate|guide me|start task|start a guided|start guided|walk me through|assist me|next step|continue task|continue the guided|i found it|step by step)\b",
            q_lower,
        )) or "routine" in q_lower

        # 0. Repeat / speech controls and general "how-to / capabilities" questions
        if re.match(
            r"^(?:repeat(?: that)?|say that again|what did you say|pardon|come again|stop speaking|stop audio|speak slower|speak faster|slower|faster|volume up|louder|check for updates?|update(?: the)? app|is there an? (?:app )?update|latest version)$",
            q_lower,
        ):
            return ("APP_CONTROL", max(prob, 0.92))
        if is_how_to_general:
            return ("GENERAL_QUERY", max(prob, 0.90))

        # 1. Privacy / clear / delete all data requests
        if any(k in q_lower for k in [
            "clear my saved", "delete all", "wipe", "erase my", "erase all", "erase everything",
            "forget everything", "forget all", "purge all", "clear all memory", "clear visual memory",
            "clear all saved", "clear all private", "clear private", "clear database",
            "reset visual memory", "reset my private", "delete stored medicine",
            "delete everything from", "remove all remembered", "remove my personal memory",
        ]):
            return ("PRIVACY_REQUEST", max(prob, 0.92))

        # 2. Explicit baseline save/update/reset & change-detection queries (before MEMORY_STORE "save this")
        if any(k in q_lower for k in [
            "baseline", "what changed", "what change", "since earlier",
            "still in place", "different on", "compare current view", "compare with",
        ]):
            return ("CHANGE_DETECTION", max(prob, 0.88))

        # 3. Multi-step Task Assistance & Daily Routine queries
        if is_task_or_routine and "cancel" not in q_lower and "stop task" not in q_lower:
            if any(k in q_lower for k in ["routine", "morning", "daily", "evening", "sweep"]):
                return ("ROUTINE_QUERY", max(prob, 0.88))
            return ("TASK_ASSISTANCE", max(prob, 0.88))

        # 4. Medical expiry registration, update, deletion & retrieval
        if any(k in q_lower for k in ["expire", "expires", "expired", "expiring", "expiry", "expiration", "best before", "use by"]):
            return ("EXPIRY_QUERY", max(prob, 0.90))
        if any(k in q_lower for k in [
            "remember this medicine", "track this medicine", "register this medicine",
            "medicine i registered", "registered medicine", "delete medicine", "remove medicine",
        ]):
            return ("EXPIRY_QUERY", max(prob, 0.90))
        if re.search(r"\b(?:track|register|remember|save|update|delete|remove|check)\s+(?:my\s+|the\s+)?[a-z0-9\s]+?(?:\s+expiry|\s+medicine)$", q_lower):
            return ("EXPIRY_QUERY", max(prob, 0.90))
        if any(m in q_lower for m in ["paracetamol", "ibuprofen", "aspirin", "amoxicillin", "insulin", "medicine"]) and any(
            v in q_lower for v in ["track", "register", "registered", "saved", "delete", "remove", "did i save", "remember my", "remember this"]
        ):
            return ("EXPIRY_QUERY", max(prob, 0.90))

        # 5. Memory Retrieval BEFORE Memory Store
        if any(k in q_lower for k in [
            "what items did i", "what did i ask you to remember", "what did i save", "list saved", "list all saved",
            "do you remember where", "can you remember where", "remember where my",
            "where did i keep", "where did i put", "where did i leave", "where did i place",
            "where was my", "where were my", "last location of", "last recorded",
            "where are my", "where are the", "where is my", "where is the", "where s my",
            "tell me where", "can you find my", "have you seen my", "remind me where",
        ]):
            if not q_lower.startswith("remember where"):
                return ("MEMORY_RETRIEVE", max(prob, 0.90))
        if re.search(r"\b(?:find|look up|check|retrieve)\b.+\b(?:memory|saved)\b", q_lower):
            return ("MEMORY_RETRIEVE", max(prob, 0.90))
        if re.search(r"\bwhere\s+(?:my|the)\s+.+?\s+(?:is|are|was|were)\b", q_lower):
            return ("MEMORY_RETRIEVE", max(prob, 0.90))

        # 6. Memory Storage, Location Updates & Per-Item Deletion
        if re.search(r"\b(?:forget|delete|remove)\s+(?:my\s+|the\s+)?.+", q_lower) and (
            "memory" in q_lower or re.search(r"^(?:forget|delete|remove)\s+(?:my\s+)?[a-z0-9\s]+$", q_lower)
        ):
            return ("MEMORY_STORE", max(prob, 0.90))
        if any(k in q_lower for k in ["remember", "save this", "store this", "keep track of"]):
            return ("MEMORY_STORE", max(prob, 0.90))
        if re.search(r"\b(?:save|store)\s+(?:my\s+|the\s+)?.+?\s+(?:on|at|in|near|under|by|inside)\s+", q_lower):
            return ("MEMORY_STORE", max(prob, 0.90))
        if re.search(r"\b(?:i\s+)?(?:moved|shifted|kept|put|placed|left)\s+(?:my\s+|the\s+).+?\s+(?:to|into|onto|on|at|in|near|under|by|inside)\s+", q_lower):
            return ("MEMORY_STORE", max(prob, 0.90))

        # 7. Medicine / Prescription Visual Identification
        if any(k in q_lower for k in ["what medicine", "what is this medicine", "identify this medicine", "paracetamol", "ibuprofen", "pill", "tablet", "capsule", "prescription"]):
            return ("MEDICINE_READING", max(prob, 0.88))

        # 8. Text / OCR Reading
        if any(k in q_lower for k in ["read the text", "read text", "read this", "what does this say", "what does it say", "what is written"]) or q_lower in {"read it", "can you read this"}:
            if "bill" in q_lower or "receipt" in q_lower:
                return ("BILL_READING", max(prob, 0.88))
            return ("DOCUMENT_READING", max(prob, 0.88))

        # 9. Explicit Scene Description & Short Everyday Visual / Lighting / Color Questions
        if any(k in q_lower for k in [
            "describe the scene", "describe the surroundings", "describe surroundings",
            "describe what", "tell me what you see", "tell me what s in front",
            "what can you see", "what do you see", "what is in front of me",
            "what s in front", "whats in front", "what is around me", "what s around",
            "whats around", "look around", "scan the room", "tell me about the objects",
            "describe the objects", "describe objects", "what color", "what colour",
            "is the light on", "lights on", "is it dark", "is it bright", "check lighting", "how bright",
        ]) or q_lower in {
            "describe this", "what is this", "whats this", "what s this",
            "what is that", "whats that", "what s that",
            "what am i pointing at", "what am i looking at", "what am i holding",
        }:
            return ("SCENE_DESCRIPTION", max(prob, 0.90))

        # 10. Short Object Identification & Hazard Questions
        if q_lower in {
            "what object is this", "what item is this", "identify this object",
            "identify this", "what thing is this",
        } or any(
            q_lower.startswith(p)
            for p in ["is there a ", "is there an ", "are there any ", "do you see a ", "do you see an ", "can you see a ", "how many "]
        ):
            return ("OBJECT_IDENTIFICATION", max(prob, 0.88))
        if any(k in q_lower for k in ["blocking me", "in my way", "safe to walk", "bump into"]):
            return ("HAZARD_QUERY", max(prob, 0.88))

        # 11. Disambiguate change-detection queries
        if raw_label == "SCENE_DESCRIPTION" and prob < 0.85 and any(
            k in q_lower for k in ["changed", "what change", "since earlier", "different on", "still in place", "baseline"]
        ):
            return ("CHANGE_DETECTION", max(prob, 0.84))

        return (raw_label, prob)

    def classify(self, query: str) -> Tuple[str, float, str]:
        """Returns (raw_label, probability, confidence_level)"""
        if not self.is_loaded or not self.coefs:
            raw_label, prob = self._disambiguate_conversational_intent(query, "UNKNOWN", 0.30)
            conf = "HIGH" if prob >= self.high_threshold else ("MEDIUM" if prob >= self.low_threshold else "LOW")
            return (raw_label, prob, conf)

        feature_vec = self.transform(query)
        num_classes = len(self.classes)
        logits = [0.0] * num_classes

        for c in range(num_classes):
            score = self.intercepts[c]
            coef_row = self.coefs[c]
            score += sum(f * w for f, w in zip(feature_vec, coef_row))
            logits[c] = score

        max_logit = max(logits)
        exp_scores = [math.exp(l - max_logit) for l in logits]
        sum_exp = sum(exp_scores)
        probs = [e / sum_exp for e in exp_scores]

        max_idx = max(range(num_classes), key=lambda i: probs[i])
        raw_label = self.classes[max_idx]
        prob = probs[max_idx]

        raw_label, prob = self._disambiguate_conversational_intent(query, raw_label, prob)

        conf = "LOW"
        if prob >= self.high_threshold:
            conf = "HIGH"
        elif prob >= self.low_threshold:
            conf = "MEDIUM"

        return (raw_label, prob, conf)
