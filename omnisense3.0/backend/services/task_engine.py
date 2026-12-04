"""
Multi-Step Task State Machine Service:
Persists active interactive guidance tasks (guided item search, guided document/medicine scan,
guided expiry check, and daily routine sweep) across turns in SQLite.
"""

import json
import re
import uuid
from datetime import datetime
from typing import Any, Dict, Optional
from database import BackendDatabase


class TaskEngineService:
    def __init__(self, db: Optional[BackendDatabase] = None):
        self.db = db or BackendDatabase()

    @staticmethod
    def _extract_target_item(query: str) -> str:
        q = query.lower().strip()
        patterns = [
            r"(?:find|locate|search for|check)\s+(?:my|the|a|an)?\s*([a-z0-9\s]+)",
            r"(?:read|scan)\s+(?:my|the|a|an|this)?\s*([a-z0-9\s]+)",
        ]
        for pat in patterns:
            m = re.search(pat, q)
            if m:
                candidate = re.sub(r"\b(step by step|please|for me|on the table|on the desk)\b", "", m.group(1)).strip()
                if candidate:
                    return candidate
        return ""

    @staticmethod
    def _detect_task_type(query: str) -> str:
        q = query.lower()
        if any(k in q for k in ["routine", "morning", "daily", "sweep", "evening"]):
            return "routine_sweep"
        if any(k in q for k in ["expiry", "expire", "expiration"]):
            return "guided_expiry_check"
        if any(k in q for k in ["read", "scan", "document", "receipt", "bill", "medicine", "prescription", "label", "paper"]):
            return "guided_document_read"
        return "guided_search"

    def get_active_task(self, user_id: str = "default_user") -> Optional[Dict[str, Any]]:
        row = self.db.fetch_one(
            "SELECT * FROM task_sessions WHERE user_id = ? AND state NOT IN ('completed', 'cancelled') ORDER BY updated_at DESC LIMIT 1",
            (user_id,),
        )
        if not row:
            return None
        row["context"] = json.loads(row.pop("context_json", "{}") or "{}")
        return row

    def _upsert_session(self, session: Dict[str, Any]) -> None:
        self.db.execute(
            """
            INSERT INTO task_sessions (session_id, user_id, task_type, target_item, state, step_index, context_json, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(session_id) DO UPDATE SET
                task_type = excluded.task_type,
                target_item = excluded.target_item,
                state = excluded.state,
                step_index = excluded.step_index,
                context_json = excluded.context_json,
                updated_at = excluded.updated_at
            """,
            (
                session["session_id"],
                session["user_id"],
                session["task_type"],
                session.get("target_item", ""),
                session["state"],
                int(session["step_index"]),
                json.dumps(session.get("context", {})),
                datetime.now().isoformat(),
            ),
        )

    def cancel_task(self, user_id: str = "default_user") -> Dict[str, Any]:
        active = self.get_active_task(user_id=user_id)
        if not active:
            return {"cancelled": False, "response": "There is no active task to cancel."}
        active["state"] = "cancelled"
        self._upsert_session(active)
        return {
            "cancelled": True,
            "session_id": active["session_id"],
            "response": f"Cancelled active {active['task_type'].replace('_', ' ')} task.",
        }

    def start_or_advance_task(
        self,
        user_id: str,
        query: str,
        vision_result: Optional[Dict[str, Any]],
        memory_service: Any,
        expiry_service: Any,
    ) -> Dict[str, Any]:
        q_lower = query.lower().strip()
        if any(k in q_lower for k in ["cancel", "stop task", "abort", "quit task"]):
            res = self.cancel_task(user_id=user_id)
            return {
                "response": res["response"],
                "task_state": {"state": "cancelled", "is_complete": True},
            }

        active = self.get_active_task(user_id=user_id)
        if active is not None and (any(k in q_lower for k in ["found it", "finish task"]) or q_lower == "done"):
            active["state"] = "completed"
            self._upsert_session(active)
            target_lbl = active.get("target_item") or "item"
            return {
                "response": f"Great, marked guided search for {target_lbl} as complete.",
                "task_state": {
                    "session_id": active["session_id"],
                    "task_type": active["task_type"],
                    "target_item": active.get("target_item", ""),
                    "state": "completed",
                    "step_index": int(active["step_index"]),
                    "total_steps": 3,
                    "is_complete": True,
                },
            }
        if active is None:
            task_type = self._detect_task_type(query)
            target_item = self._extract_target_item(query)
            active = {
                "session_id": f"task_{uuid.uuid4().hex[:8]}",
                "user_id": user_id,
                "task_type": task_type,
                "target_item": target_item,
                "state": "scanning",
                "step_index": 1,
                "context": {"initial_query": query},
            }
        else:
            active["step_index"] = int(active["step_index"]) + 1

        objects = vision_result.get("objects", []) if vision_result else []
        text_lines = vision_result.get("text", []) if vision_result else []
        ocr_analysis = vision_result.get("ocr_analysis", {}) if vision_result else {}

        task_type = active["task_type"]
        target = (active.get("target_item") or "").lower()
        step = active["step_index"]

        # 1. Routine Sweep (3-stage indoor check)
        if task_type == "routine_sweep":
            hazards = [
                o for o in objects
                if (o.get("label") or "").lower() in {"chair", "dining table", "couch", "backpack", "suitcase", "bottle", "cup"}
            ]
            expiring = expiry_service.get_expiring_soon(days=7, user_id=user_id)
            memories = memory_service.list_memories(user_id=user_id)
            parts = []
            if objects:
                parts.append(f"Step 1 Scene Check: {vision_result.get('scene', '')}")
            else:
                parts.append("Step 1 Scene Check: No objects currently visible in frame.")
            if hazards:
                parts.append(
                    "Step 2 Path Check: Keep clear of "
                    + ", ".join(f"{h['label']} ({h.get('spatialLocation', 'ahead')})" for h in hazards[:3])
                    + "."
                )
            else:
                parts.append("Step 2 Path Check: No immediate obstacles detected in view.")
            if expiring:
                parts.append(
                    "Step 3 Expiry Alert: "
                    + ", ".join(f"{e['item']} ({e['expiry_date']})" for e in expiring[:3])
                    + "."
                )
            else:
                parts.append("Step 3 Expiry Alert: No items expiring within 7 days.")
            if memories:
                parts.append(
                    f"Saved Essentials: {memories[0]['user_defined_name']} was last recorded at {memories[0]['location_context']}."
                )

            active["state"] = "completed"
            self._upsert_session(active)
            return {
                "response": " ".join(parts),
                "task_state": {
                    "session_id": active["session_id"],
                    "task_type": task_type,
                    "state": "completed",
                    "step_index": step,
                    "total_steps": 3,
                    "is_complete": True,
                },
            }

        # 2. Guided Document / Medicine / Bill Reading
        if task_type == "guided_document_read":
            if not text_lines:
                active["state"] = "aligning_camera"
                self._upsert_session(active)
                return {
                    "response": (
                        f"Step {step}: No readable text detected yet. Hold the document 20 to 30 centimeters "
                        "in front of the camera under good lighting, then tap the mic or Next Step."
                    ),
                    "task_state": {
                        "session_id": active["session_id"],
                        "task_type": task_type,
                        "state": "aligning_camera",
                        "step_index": step,
                        "total_steps": 3,
                        "is_complete": False,
                    },
                }

            summary = ocr_analysis.get("summary") or " ".join(text_lines[:4])
            exp_date = ocr_analysis.get("extracted_expiry_date")
            saved_note = ""
            if exp_date:
                item_name = ocr_analysis.get("detected_item_name") or "Scanned Item"
                expiry_service.store_expiry(
                    item=item_name,
                    category=ocr_analysis.get("category", "general"),
                    expiry_date=exp_date,
                    source="Guided Document Task",
                    user_id=user_id,
                )
                saved_note = f" Saved expiry date {exp_date} to expiry tracking."
            active["state"] = "completed"
            self._upsert_session(active)
            return {
                "response": f"Document scan complete. {summary}{saved_note}",
                "task_state": {
                    "session_id": active["session_id"],
                    "task_type": task_type,
                    "state": "completed",
                    "step_index": step,
                    "total_steps": 3,
                    "is_complete": True,
                },
            }

        # 3. Guided Expiry Check
        if task_type == "guided_expiry_check":
            exp_date = ocr_analysis.get("extracted_expiry_date")
            item_name = ocr_analysis.get("detected_item_name") or target or "scanned item"
            if exp_date:
                expiry_service.store_expiry(
                    item=item_name,
                    category=ocr_analysis.get("category", "general"),
                    expiry_date=exp_date,
                    source="Guided Task OCR",
                    user_id=user_id,
                )
                active["state"] = "completed"
                self._upsert_session(active)
                return {
                    "response": f"Expiry check complete. Detected {item_name} with expiry date {exp_date}, saved to expiry tracking.",
                    "task_state": {
                        "session_id": active["session_id"],
                        "task_type": task_type,
                        "state": "completed",
                        "step_index": step,
                        "total_steps": 2,
                        "is_complete": True,
                    },
                }

            active["state"] = "aligning_camera"
            self._upsert_session(active)
            return {
                "response": (
                    f"Step {step}: I could not read an expiry date yet. Rotate the {target or 'package'} slowly "
                    "to show the printed EXP or Best Before label, then tap Next Step."
                ),
                "task_state": {
                    "session_id": active["session_id"],
                    "task_type": task_type,
                    "state": "aligning_camera",
                    "step_index": step,
                    "total_steps": 2,
                    "is_complete": False,
                },
            }

        # 4. Guided Object Search (Default)
        if not target:
            active["state"] = "awaiting_target"
            self._upsert_session(active)
            return {
                "response": "Step 1: Which item would you like me to help you find? Please say or type the item name.",
                "task_state": {
                    "session_id": active["session_id"],
                    "task_type": task_type,
                    "state": "awaiting_target",
                    "step_index": step,
                    "total_steps": 3,
                    "is_complete": False,
                },
            }

        from services.vision_engine import VisionEngine
        matched_list = VisionEngine.find_matching_objects(target, objects)
        matched = matched_list[0] if matched_list else None

        if matched:
            bbox = matched.get("boundingBox", {})
            cx = (float(bbox.get("left", 0.5)) + float(bbox.get("right", 0.5))) / 2.0
            area = max(0.0, float(bbox.get("right", 0.5)) - float(bbox.get("left", 0.5))) * max(
                0.0, float(bbox.get("bottom", 0.5)) - float(bbox.get("top", 0.5))
            )
            loc = matched.get("spatialLocation", "in front of you")
            if 0.33 <= cx <= 0.66 and area >= 0.06:
                active["state"] = "completed"
                self._upsert_session(active)
                return {
                    "response": f"Target confirmed: Your {matched['label']} is {loc} right ahead of you.",
                    "task_state": {
                        "session_id": active["session_id"],
                        "task_type": task_type,
                        "target_item": active["target_item"],
                        "state": "completed",
                        "step_index": step,
                        "total_steps": 3,
                        "is_complete": True,
                    },
                }
            pan_hint = "Turn slightly left" if cx < 0.33 else ("Turn slightly right" if cx > 0.66 else "Move a step closer")
            active["state"] = "guiding_user"
            self._upsert_session(active)
            return {
                "response": f"Step {step}: I spotted {matched['label']} {loc}. {pan_hint} and capture again to confirm.",
                "task_state": {
                    "session_id": active["session_id"],
                    "task_type": task_type,
                    "target_item": active["target_item"],
                    "state": "guiding_user",
                    "step_index": step,
                    "total_steps": 3,
                    "is_complete": False,
                },
            }

        # Not found in current camera frame -> check visual memory hint
        memory_hint = ""
        if step == 1:
            mem_res = memory_service.retrieve_memory(target, user_id=user_id)
            if "could not find" not in mem_res.lower() and "not yet recorded" not in mem_res.lower():
                memory_hint = f" Memory hint: {mem_res}"

        direction_prompt = "pan slowly to your left" if step % 2 == 1 else "pan slowly to your right"
        active["state"] = "scanning"
        self._upsert_session(active)
        return {
            "response": (
                f"Step {step}: I do not see '{active['target_item']}' in the current view.{memory_hint} "
                f"Please {direction_prompt} and tap Next Step."
            ),
            "task_state": {
                "session_id": active["session_id"],
                "task_type": task_type,
                "target_item": active["target_item"],
                "state": "scanning",
                "step_index": step,
                "total_steps": 3,
                "is_complete": False,
            },
        }
