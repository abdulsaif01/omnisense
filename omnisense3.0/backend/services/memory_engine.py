import json
import math
import re
from typing import Dict, List, Optional, Any
from datetime import datetime
from database import BackendDatabase


class VisualMemoryEngineService:
    """
    Persistent SQLite-backed visual memory service with:
    - Natural-language storage & move updates ("Remember that I kept...", "I moved my keys to the bedroom")
    - Semantic (cosine similarity), singular/plural, and keyword retrieval
    - Contextual natural-language timestamps & location history retention
    """

    MIN_DETECTION_CONFIDENCE = 0.45

    RETRIEVAL_STOP_WORDS = {
        "where", "did", "keep", "kept", "put", "place", "placed", "leave", "left",
        "find", "was", "were", "are", "is", "the", "my", "last", "seen", "recorded",
        "location", "what", "items", "ask", "you", "remember", "have", "saved",
        "memory", "visual", "can", "could", "tell", "remind", "previously", "history",
        "does", "do", "been", "any", "all", "please", "give", "show", "about",
    }

    def __init__(self, db: Optional[BackendDatabase] = None):
        self.db = db or BackendDatabase()

    @staticmethod
    def calculate_cosine_similarity(vec_a: List[float], vec_b: List[float]) -> float:
        if not vec_a or not vec_b or len(vec_a) != len(vec_b):
            return 0.0
        dot = sum(a * b for a, b in zip(vec_a, vec_b))
        norm_a = math.sqrt(sum(a * a for a in vec_a))
        norm_b = math.sqrt(sum(b * b for b in vec_b))
        if norm_a == 0.0 or norm_b == 0.0:
            return 0.0
        return dot / (norm_a * norm_b)

    @staticmethod
    def build_fallback_embedding(vision_result: Optional[Dict[str, Any]]) -> List[float]:
        if not vision_result:
            return []
        objects = vision_result.get("objects", [])
        if not objects:
            return []
        top = objects[0]
        bbox = top.get("boundingBox", {})
        label = (top.get("label") or "").lower()
        label_hash = sum(ord(c) for c in label) % 97 / 97.0
        return [
            round(float(bbox.get("left", 0.0)), 4),
            round(float(bbox.get("top", 0.0)), 4),
            round(float(bbox.get("right", 0.0)), 4),
            round(float(bbox.get("bottom", 0.0)), 4),
            round(float(top.get("confidence", 0.5)), 4),
            round(label_hash, 4),
        ]

    @staticmethod
    def _normalize_token(token: str) -> str:
        t = token.lower().strip()
        if len(t) > 4 and t.endswith(("shes", "ches", "xes", "zes", "sses")):
            return t[:-2]
        if len(t) > 3 and t.endswith("s") and not t.endswith("ss"):
            return t[:-1]
        return t

    @staticmethod
    def format_contextual_timestamp(iso_ts: str, now: Optional[datetime] = None) -> str:
        try:
            dt = datetime.fromisoformat(iso_ts)
        except Exception:
            return "recently"
        ref = now or datetime.now()
        delta_days = (ref.date() - dt.date()).days
        time_str = dt.strftime("%I:%M %p").lstrip("0")
        if delta_days == 0:
            return f"today at {time_str}"
        if delta_days == 1:
            return f"yesterday at {time_str}"
        return f"on {dt.strftime('%b %d')} at {time_str}"

    @staticmethod
    def build_visual_description(item_name: str, location: str, objects: List[Dict[str, Any]]) -> str:
        nearby = [
            o.get("label") for o in objects
            if o.get("label") and o.get("label").lower() != item_name.lower()
        ]
        if nearby:
            unique_nearby = list(dict.fromkeys(nearby))[:3]
            return f"{item_name} {location}, near {', '.join(unique_nearby)}"
        return f"{item_name} {location}"

    def store_memory(
        self,
        object_name: str,
        user_defined_name: str,
        location_context: str,
        description: str = "",
        confidence: float = 0.90,
        request_id: Optional[str] = None,
        embedding: Optional[List[float]] = None,
        user_id: str = "default_user",
    ) -> Dict[str, Any]:
        ts = datetime.now().isoformat()
        emb = embedding or []
        obj_clean = object_name.strip()
        user_clean = user_defined_name.strip()
        loc_clean = location_context.strip()
        desc_clean = description.strip() or f"{user_clean} at {loc_clean}"

        norm_target = self._normalize_token(user_clean)
        existing_rows = self.list_memories(user_id=user_id)
        existing = None
        for r in existing_rows:
            if (
                r["user_defined_name"].lower() == user_clean.lower()
                or self._normalize_token(r["user_defined_name"]) == norm_target
            ):
                existing = r
                break

        if existing:
            row_id = existing["id"]
            history = list(existing.get("history") or [])
            history.append(
                {
                    "location_context": existing["location_context"],
                    "description": existing.get("description", ""),
                    "timestamp": existing["timestamp"],
                }
            )
            self.db.execute(
                """
                UPDATE visual_memory
                SET object_name = ?, user_defined_name = ?, location_context = ?, description = ?,
                    confidence = ?, request_id = ?, embedding = ?, history_json = ?, timestamp = ?
                WHERE id = ?
                """,
                (
                    obj_clean,
                    user_clean,
                    loc_clean,
                    desc_clean,
                    float(confidence),
                    request_id,
                    json.dumps(emb),
                    json.dumps(history[-10:]),
                    ts,
                    row_id,
                ),
            )
            updated = True
        else:
            history = []
            row_id = self.db.execute(
                """
                INSERT INTO visual_memory
                (user_id, object_name, user_defined_name, location_context, description, confidence, request_id, embedding, history_json, timestamp)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    user_id,
                    obj_clean,
                    user_clean,
                    loc_clean,
                    desc_clean,
                    float(confidence),
                    request_id,
                    json.dumps(emb),
                    json.dumps(history),
                    ts,
                ),
            )
            updated = False

        record = {
            "id": row_id,
            "user_id": user_id,
            "object_name": obj_clean,
            "user_defined_name": user_clean,
            "location_context": loc_clean,
            "description": desc_clean,
            "timestamp": ts,
            "confidence": float(confidence),
            "request_id": request_id,
            "embedding": emb,
            "history": history,
            "updated_existing": updated,
        }
        print(f"[BACKEND MEMORY] Persisted memory #{row_id} (updated={updated}): '{user_clean}' at '{loc_clean}'")
        return record

    def extract_and_store_structured(
        self,
        query: str,
        vision_result: Optional[Dict[str, Any]] = None,
        user_id: str = "default_user",
        embedding: Optional[List[float]] = None,
    ) -> Dict[str, Any]:
        """
        Extracts item name, location, visual description, and confidence from query + vision frame.
        Handles:
        - 'Remember that I kept my keys on the study table.'
        - 'I moved my keys to the bedroom.'
        - 'Remember this.' / 'Save this item.'
        """
        objects = vision_result.get("objects", []) if vision_result else []
        confident_objects = [o for o in objects if float(o.get("confidence", 0.0)) >= self.MIN_DETECTION_CONFIDENCE]
        request_id = vision_result.get("request_id") if vision_result else None

        q_clean = query.strip().rstrip(".!?")

        # 0. Targeted deletion: "Forget my keys" / "Delete keys from visual memory"
        del_match = re.search(
            r"^(?:forget|delete|remove)\s+(?:my\s+|the\s+)?([a-z0-9\s]+?)(?:\s+from\s+(?:visual\s+)?memory)?$",
            q_clean,
            re.IGNORECASE,
        )
        if del_match:
            target = del_match.group(1).strip()
            del_res = self.delete_memory(target, user_id=user_id)
            return {
                "saved": False,
                "deleted": del_res["deleted"],
                "deleted_item": target,
                "needs_clarification": False,
                "response": del_res["response"],
            }

        item_name = ""
        location = ""
        confidence = 0.90

        # 1. Explicit placement / move / update: "I kept my phone in the bedroom", "I moved my keys to the kitchen"
        move_match = re.search(
            r"(?:i\s+)?(?:moved|put|placed|shifted|kept|left)\s+(?:my\s+|the\s+)?([a-z0-9\s]+?)\s+(?:to|into|onto|on|at|in|near|under|by|inside)\s+(?:the\s+)?([a-z0-9\s]+)$",
            q_clean,
            re.IGNORECASE,
        )
        if move_match:
            item_name = move_match.group(1).strip()
            location = move_match.group(2).strip()

        # 2. Explicit remember/save statement: "Remember that I kept my wallet on the table" / "Save my keys on the desk"
        if not item_name:
            kept_loc_match = re.search(
                r"(?:remember|save|store)\s+(?:that\s+)?(?:i\s+(?:kept|put|left|placed)\s+)?(?:my\s+|the\s+)?([a-z0-9\s]+?)\s+(?:(?:is|are|was|were)\s+)?(?:kept\s+|placed\s+|left\s+)?(?:on|at|in|into|onto|near|under|by|inside)\s+(?:the\s+)?([a-z0-9\s]+)$",
                q_clean,
                re.IGNORECASE,
            )
            if kept_loc_match:
                item_name = kept_loc_match.group(1).strip()
                location = kept_loc_match.group(2).strip()

        # 3. "Remember where I kept my wallet" / "Remember my keys"
        if not item_name:
            kept_match = re.search(
                r"(?:remember|save|store)\s+(?:where\s+i\s+(?:kept|put|left|placed)\s+)?(?:my\s+|the\s+)?([a-z0-9\s]+)$",
                q_clean,
                re.IGNORECASE,
            )
            if kept_match:
                candidate = kept_match.group(1).strip()
                cleaned = re.sub(r"^(?:this|that|it|object|item|spot)\b", "", candidate, flags=re.IGNORECASE).strip()
                cleaned = re.sub(r"\b(?:in\s+memory|in\s+visual\s+memory|for\s+me|right\s+now)\b", "", cleaned, flags=re.IGNORECASE).strip()
                if cleaned and cleaned.lower() not in {"this", "that", "it", "item", "object"}:
                    item_name = cleaned

        # 4. "Remember this as my office keys"
        as_match = re.search(
            r"(?:remember|save|store)\s+(?:this|it|object|item)?(?:\s+[a-z]+)?\s+as\s+(?:my\s+)?([a-z0-9\s]+)$",
            q_clean,
            re.IGNORECASE,
        )
        if as_match:
            item_name = as_match.group(1).strip()

        # 5. Follow-up clarification response: "It is my wallet on the study table"
        if not item_name:
            clarify_match = re.search(
                r"(?:it\s+is|this\s+is|that\s+is|my)?\s*([a-z0-9\s]+?)\s+(?:is\s+)?(?:on|at|in|near|under|by)\s+(?:the\s+)?([a-z0-9\s]+)$",
                q_clean,
                re.IGNORECASE,
            )
            if clarify_match:
                cand_item = re.sub(r"^(?:it|this|that|is|my|the|a|an)\s+", "", clarify_match.group(1).strip(), flags=re.IGNORECASE).strip()
                if cand_item and cand_item.lower() not in {"it", "this", "that"}:
                    item_name = cand_item
                    location = clarify_match.group(2).strip()

        item_name = re.sub(r"^(?:(?:that|the|my|this|a|an)\s+)+", "", item_name, flags=re.IGNORECASE).strip()

        # Use camera detections when confident
        if confident_objects:
            from services.vision_engine import VisionEngine
            matched_obj = None
            if item_name:
                for obj in confident_objects:
                    lbl = (obj.get("label") or "").lower()
                    if VisionEngine.matches_query_label(item_name, lbl) or lbl in item_name.lower() or item_name.lower() in lbl:
                        matched_obj = obj
                        break
            if matched_obj is None and item_name and not location:
                nearby_names = ", ".join(dict.fromkeys(o.get("label", "object") for o in confident_objects[:3]))
                return {
                    "saved": False,
                    "needs_clarification": True,
                    "pending_item": item_name,
                    "response": (
                        f"I heard {item_name}, and I see {nearby_names} in view, "
                        f"but I could not confirm where your {item_name} is placed. Please tell me where you kept it."
                    ),
                }
            top_obj = matched_obj or confident_objects[0]
            if not item_name:
                item_name = top_obj.get("name") or top_obj.get("label", "")
            if not location:
                nearby = [o.get("label") for o in confident_objects if o is not top_obj and o.get("label")]
                spatial = top_obj.get("spatialLocation", "in front of you")
                location = f"{spatial} near {nearby[0]}" if nearby else spatial
            confidence = float(top_obj.get("confidence", 0.85))
        elif item_name and not location:
            return {
                "saved": False,
                "needs_clarification": True,
                "pending_item": item_name,
                "response": f"I heard {item_name}, but I could not see where it is placed. Please point the camera at it or tell me where you kept your {item_name}.",
            }

        if not item_name:
            return {
                "saved": False,
                "needs_clarification": True,
                "pending_item": "",
                "response": "I couldn't clearly identify the item from the camera. Please tell me what this item is and where you placed it.",
            }

        final_loc = location or "in front of you"
        description = self.build_visual_description(item_name, final_loc, confident_objects)
        final_embedding = embedding or self.build_fallback_embedding(vision_result)
        record = self.store_memory(
            object_name=item_name,
            user_defined_name=item_name,
            location_context=final_loc,
            description=description,
            confidence=confidence,
            request_id=request_id,
            embedding=final_embedding,
            user_id=user_id,
        )
        if not record.get("id"):
            return {
                "saved": False,
                "needs_clarification": False,
                "response": "Database error: could not verify saving the item. Please try again.",
            }

        verb = "Updated" if record.get("updated_existing") else "Saved"
        return {
            "saved": True,
            "needs_clarification": False,
            "record": record,
            "response": f"{verb} your {item_name} in visual memory at {final_loc}.",
        }

    def extract_and_store_from_query_and_vision(
        self,
        query: str,
        vision_result: Optional[Dict[str, Any]] = None,
        user_id: str = "default_user",
        embedding: Optional[List[float]] = None,
    ) -> str:
        return self.extract_and_store_structured(
            query=query,
            vision_result=vision_result,
            user_id=user_id,
            embedding=embedding,
        )["response"]

    def extract_and_store_from_query(self, query: str, user_id: str = "default_user") -> str:
        return self.extract_and_store_from_query_and_vision(query, None, user_id=user_id)

    def list_memories(self, user_id: str = "default_user") -> List[Dict[str, Any]]:
        rows = self.db.fetch_all(
            "SELECT * FROM visual_memory WHERE user_id = ? ORDER BY timestamp DESC, id DESC",
            (user_id,),
        )
        for r in rows:
            try:
                r["embedding"] = json.loads(r.get("embedding") or "[]")
            except Exception:
                r["embedding"] = []
            try:
                r["history"] = json.loads(r.get("history_json") or "[]")
            except Exception:
                r["history"] = []
        return rows

    def retrieve_memory(
        self,
        query: str,
        user_id: str = "default_user",
        query_embedding: Optional[List[float]] = None,
        similarity_threshold: float = 0.78,
        now: Optional[datetime] = None,
    ) -> str:
        q = query.lower().strip()
        records = self.list_memories(user_id=user_id)
        if not records:
            return "I have not yet recorded any items in visual memory."

        if any(p in q for p in ["list all", "everything", "what did i save", "all saved", "what items did i", "ask you to remember"]):
            summary = ", ".join(
                f"{r['user_defined_name']} at {r['location_context']} ({self.format_contextual_timestamp(r['timestamp'], now=now)})"
                for r in records[:5]
            )
            return f"Your remembered items are: {summary}."

        q_tokens = {
            self._normalize_token(t)
            for t in re.findall(r"[a-z0-9]+", q)
            if len(t) > 2 and t not in self.RETRIEVAL_STOP_WORDS
        }
        mem_synonyms = {
            "glass": {"spectacle", "eyeglass"},
            "spectacle": {"glass", "eyeglass"},
            "phone": {"smartphone", "mobile", "cell"},
            "smartphone": {"phone", "mobile", "cell"},
            "cell": {"phone", "smartphone"},
            "cane": {"stick", "walking"},
            "stick": {"cane", "walking"},
            "couch": {"sofa"},
            "sofa": {"couch"},
            "mug": {"cup", "tumbler"},
            "cup": {"mug", "tumbler"},
            "purse": {"wallet", "handbag"},
            "wallet": {"purse"},
        }
        expanded_q_tokens = set(q_tokens)
        for t in q_tokens:
            expanded_q_tokens.update(mem_synonyms.get(t, set()))

        matched_record = None
        best_score = 0.0
        for item in records:
            obj_name = item["object_name"].lower()
            user_name = item["user_defined_name"].lower()
            score = 0.0

            if q == user_name or q == obj_name:
                score += 120.0
            elif user_name and len(user_name) >= 3 and user_name in q:
                score += 70.0 + len(user_name)
            elif obj_name and len(obj_name) >= 3 and obj_name in q:
                score += 50.0 + len(obj_name)
            elif q and len(q) >= 3 and q in user_name:
                score += 45.0

            item_tokens = {
                self._normalize_token(t)
                for t in re.findall(r"[a-z0-9]+", f"{obj_name} {user_name}")
                if len(t) > 2
            }
            overlap = expanded_q_tokens & item_tokens
            if overlap:
                union_len = len(expanded_q_tokens | item_tokens)
                score += len(overlap) * 20.0 + ((len(overlap) / union_len) * 15.0 if union_len else 0.0)

            if query_embedding and item.get("embedding"):
                sim = self.calculate_cosine_similarity(query_embedding, item["embedding"])
                if sim >= similarity_threshold:
                    score += sim * 25.0

            if score > best_score:
                best_score = score
                matched_record = item

        if matched_record:
            when_str = self.format_contextual_timestamp(matched_record["timestamp"], now=now)
            item_label = matched_record["user_defined_name"]
            verb = "were" if item_label.lower().endswith("s") and not item_label.lower().endswith("ss") else "was"
            msg = f"Your {item_label} {verb} last recorded at {matched_record['location_context']} {when_str}."
            history = matched_record.get("history") or []
            if history and ("history" in q or "before" in q or "previously" in q):
                prev = history[-1]
                prev_when = self.format_contextual_timestamp(prev.get("timestamp", ""), now=now)
                msg += f" Previously it was at {prev.get('location_context')} {prev_when}."
            return msg

        if query_embedding:
            best_item = None
            best_sim = -1.0
            for item in records:
                emb = item.get("embedding") or []
                sim = self.calculate_cosine_similarity(query_embedding, emb)
                if sim > best_sim:
                    best_sim = sim
                    best_item = item
            if best_item is not None and best_sim >= similarity_threshold:
                when_str = self.format_contextual_timestamp(best_item["timestamp"], now=now)
                return (
                    f"Based on visual similarity ({best_sim:.2f}), your {best_item['user_defined_name']} "
                    f"was last recorded at {best_item['location_context']} {when_str}."
                )

        if q_tokens:
            return f"I have not recorded any location for your {' '.join(sorted(q_tokens))} yet."
        return f"I could not find a record for '{query}' in visual memory."

    def delete_memory(self, item_query: str, user_id: str = "default_user") -> Dict[str, Any]:
        target_norm = self._normalize_token(item_query.lower().strip())
        records = self.list_memories(user_id=user_id)
        for r in records:
            u_norm = self._normalize_token(r["user_defined_name"])
            o_norm = self._normalize_token(r["object_name"])
            if (
                r["user_defined_name"].lower() == item_query.lower().strip()
                or u_norm == target_norm
                or o_norm == target_norm
                or item_query.lower().strip() in r["user_defined_name"].lower()
            ):
                self.db.execute("DELETE FROM visual_memory WHERE id = ?", (r["id"],))
                return {
                    "deleted": True,
                    "item": r["user_defined_name"],
                    "response": f"Removed {r['user_defined_name']} from visual memory.",
                }
        return {
            "deleted": False,
            "item": item_query,
            "response": f"No visual memory record found for {item_query}.",
        }

    def clear_memories(self, user_id: str = "default_user") -> int:
        existing = self.list_memories(user_id=user_id)
        self.db.execute("DELETE FROM visual_memory WHERE user_id = ?", (user_id,))
        return len(existing)
