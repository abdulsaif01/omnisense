"""
Temporal Change Detection Engine:
- Stores baseline object lists and 8x8 grayscale perceptual signatures in SQLite.
- Compares current frame against baseline to report added, removed, and moved objects,
  plus frame-level visual change score.
"""

import base64
import io
import json
import math
import re
from datetime import datetime
from typing import Any, Dict, List, Optional
from PIL import Image, ImageOps
from database import BackendDatabase


class ChangeDetectionService:
    MOVE_DISTANCE_THRESHOLD = 0.14
    VISUAL_DIFF_THRESHOLD = 0.12

    def __init__(self, db: Optional[BackendDatabase] = None):
        self.db = db or BackendDatabase()

    @staticmethod
    def compute_grid_signature(image_b64: Optional[str], grid_size: int = 8) -> List[float]:
        """Computes normalized 8x8 grayscale block luminance values [0.0..1.0]."""
        if not image_b64 or not image_b64.strip():
            return []
        try:
            clean_b64 = image_b64.split(",", 1)[1] if "," in image_b64 else image_b64
            image_bytes = base64.b64decode(clean_b64)
            img = ImageOps.exif_transpose(Image.open(io.BytesIO(image_bytes))).convert("L")
            resized = img.resize((grid_size, grid_size), Image.Resampling.BILINEAR)
            pixels = list(resized.getdata())
            return [round(p / 255.0, 4) for p in pixels]
        except Exception as e:
            print(f"[CHANGE DETECTOR] Failed to compute grid signature: {e}")
            return []

    @staticmethod
    def _center_of(obj: Dict[str, Any]) -> tuple[float, float]:
        bbox = obj.get("boundingBox", {})
        cx = (float(bbox.get("left", 0.0)) + float(bbox.get("right", 0.0))) / 2.0
        cy = (float(bbox.get("top", 0.0)) + float(bbox.get("bottom", 0.0))) / 2.0
        return cx, cy

    @staticmethod
    def compute_visual_diff(sig_a: List[float], sig_b: List[float]) -> float:
        if not sig_a or not sig_b or len(sig_a) != len(sig_b):
            return 0.0
        return round(sum(abs(a - b) for a, b in zip(sig_a, sig_b)) / len(sig_a), 4)

    @staticmethod
    def compute_structural_diff(sig_a: List[float], sig_b: List[float]) -> float:
        if not sig_a or not sig_b or len(sig_a) != len(sig_b):
            return 0.0
        mean_a = sum(sig_a) / len(sig_a)
        mean_b = sum(sig_b) / len(sig_b)
        return round(sum(abs((a - mean_a) - (b - mean_b)) for a, b in zip(sig_a, sig_b)) / len(sig_a), 4)

    @staticmethod
    def is_baseline_save_query(query: str) -> bool:
        q = (query or "").lower()
        return bool(re.search(r"\b(?:save|set|update|reset|capture|record)\b.+\bbaseline\b", q)) or "new baseline" in q

    def save_baseline(
        self,
        user_id: str,
        objects: List[Dict[str, Any]],
        grid_signature: List[float],
        image_hash: Optional[str] = None,
        scene_name: str = "default",
    ) -> Dict[str, Any]:
        ts = datetime.now().isoformat()
        self.db.execute(
            """
            INSERT INTO scene_baselines (user_id, scene_name, objects_json, grid_signature_json, image_hash, timestamp)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(user_id, scene_name) DO UPDATE SET
                objects_json = excluded.objects_json,
                grid_signature_json = excluded.grid_signature_json,
                image_hash = excluded.image_hash,
                timestamp = excluded.timestamp
            """,
            (user_id, scene_name, json.dumps(objects), json.dumps(grid_signature), image_hash, ts),
        )
        return {
            "user_id": user_id,
            "scene_name": scene_name,
            "objects_count": len(objects),
            "image_hash": image_hash,
            "timestamp": ts,
        }

    def get_baseline(self, user_id: str, scene_name: str = "default") -> Optional[Dict[str, Any]]:
        row = self.db.fetch_one(
            "SELECT * FROM scene_baselines WHERE user_id = ? AND scene_name = ?",
            (user_id, scene_name),
        )
        if not row:
            return None
        return {
            "user_id": row["user_id"],
            "scene_name": row["scene_name"],
            "objects": json.loads(row["objects_json"] or "[]"),
            "grid_signature": json.loads(row["grid_signature_json"] or "[]"),
            "image_hash": row["image_hash"],
            "timestamp": row["timestamp"],
        }

    def compare_with_baseline(
        self,
        user_id: str,
        current_objects: List[Dict[str, Any]],
        current_grid_signature: List[float],
        image_hash: Optional[str] = None,
        query: str = "",
        scene_name: str = "default",
        update_baseline: bool = False,
    ) -> Dict[str, Any]:
        filtered_current = [
            o for o in current_objects
            if float(o.get("confidence", 1.0)) >= 0.30
        ]
        baseline = self.get_baseline(user_id=user_id, scene_name=scene_name)
        if baseline is None or self.is_baseline_save_query(query):
            self.save_baseline(
                user_id=user_id,
                objects=filtered_current,
                grid_signature=current_grid_signature,
                image_hash=image_hash,
                scene_name=scene_name,
            )
            labels = [o.get("label", "object") for o in filtered_current]
            prefix = "No previous baseline existed, so I saved" if baseline is None else "Updated and saved"
            desc = (
                f"{prefix} the current scene with {len(labels)} object(s) "
                f"({', '.join(labels)}) as your baseline."
                if labels
                else f"{prefix} the current scene as your baseline for future change checks."
            )
            return {
                "has_baseline": baseline is not None,
                "added": [],
                "removed": [],
                "moved": [],
                "visual_diff_score": 0.0,
                "summary": desc,
            }

        baseline_objs = list(baseline["objects"])
        remaining_current = list(filtered_current)
        moved: List[Dict[str, Any]] = []
        unchanged_objs: List[Dict[str, Any]] = []
        unchanged: List[str] = []
        removed: List[Dict[str, Any]] = []

        # Greedy closest-match pairing per label
        for base_obj in baseline_objs:
            base_label = (base_obj.get("label") or "").lower()
            candidates = [
                (idx, cur_obj)
                for idx, cur_obj in enumerate(remaining_current)
                if (cur_obj.get("label") or "").lower() == base_label
            ]
            if not candidates:
                removed.append(base_obj)
                continue

            bx, by = self._center_of(base_obj)
            best_idx = None
            best_dist = 999.0
            best_obj = None
            for idx, cur_obj in candidates:
                cx, cy = self._center_of(cur_obj)
                dist = math.hypot(cx - bx, cy - by)
                if dist < best_dist:
                    best_dist = dist
                    best_idx = idx
                    best_obj = cur_obj

            if best_idx is not None and best_obj is not None:
                remaining_current.pop(best_idx)
                old_loc = base_obj.get("spatialLocation", "")
                new_loc = best_obj.get("spatialLocation", "")
                if best_dist >= self.MOVE_DISTANCE_THRESHOLD or (old_loc and new_loc and old_loc != new_loc):
                    moved.append(
                        {
                            "label": base_obj.get("label", "object"),
                            "from": old_loc or "previous spot",
                            "to": new_loc or "new spot",
                            "distance": round(best_dist, 3),
                        }
                    )
                else:
                    unchanged.append(base_obj.get("label", "object"))
                    unchanged_objs.append(best_obj)

        added = remaining_current
        visual_diff = self.compute_visual_diff(baseline["grid_signature"], current_grid_signature)
        structural_diff = self.compute_structural_diff(baseline["grid_signature"], current_grid_signature)

        parts = []
        if query.strip():
            from services.vision_engine import VisionEngine
            t_moved = [m for m in moved if VisionEngine.matches_query_label(query, m["label"])]
            t_removed = [r for r in removed if VisionEngine.matches_query_label(query, r.get("label", ""))]
            t_unchanged = [u for u in unchanged_objs if VisionEngine.matches_query_label(query, u.get("label", ""))]
            t_added = [a for a in added if VisionEngine.matches_query_label(query, a.get("label", ""))]
            if t_moved:
                m = t_moved[0]
                parts.append(f"Yes, your {m['label']} moved from {m['from']} to {m['to']}.")
            elif t_removed:
                r = t_removed[0]
                parts.append(f"Your {r.get('label', 'item')} appears missing from its previous spot ({r.get('spatialLocation', 'in view')}).")
            elif t_unchanged:
                u = t_unchanged[0]
                parts.append(f"Yes, your {u.get('label', 'item')} is still in place ({u.get('spatialLocation', 'in view')}).")
            elif t_added:
                a = t_added[0]
                parts.append(f"A {a.get('label', 'item')} newly appeared at {a.get('spatialLocation', 'in view')}.")

        if added:
            added_desc = ", ".join(f"{o.get('label', 'object')} ({o.get('spatialLocation', 'in view')})" for o in added)
            parts.append(f"New item(s) appeared: {added_desc}.")
        if removed:
            removed_desc = ", ".join(f"{o.get('label', 'object')} (was {o.get('spatialLocation', 'in view')})" for o in removed)
            parts.append(f"Missing item(s): {removed_desc}.")
        if moved:
            moved_desc = ", ".join(f"{m['label']} moved from {m['from']} to {m['to']}" for m in moved)
            parts.append(f"Moved item(s): {moved_desc}.")

        if not parts:
            if visual_diff >= self.VISUAL_DIFF_THRESHOLD or structural_diff >= 0.08:
                parts.append(
                    f"Detected ambient visual changes in the scene (change score {visual_diff:.2f}), "
                    "though labeled objects remain in similar positions."
                )
            else:
                parts.append("No significant changes detected compared to your previous scene baseline.")

        if update_baseline:
            self.save_baseline(
                user_id=user_id,
                objects=filtered_current,
                grid_signature=current_grid_signature,
                image_hash=image_hash,
                scene_name=scene_name,
            )

        return {
            "has_baseline": True,
            "added": [o.get("label", "object") for o in added],
            "removed": [o.get("label", "object") for o in removed],
            "moved": moved,
            "unchanged": unchanged,
            "visual_diff_score": visual_diff,
            "baseline_timestamp": baseline["timestamp"],
            "summary": " ".join(parts),
        }

    def clear_baselines(self, user_id: str = "default_user") -> int:
        rows = self.db.fetch_all("SELECT id FROM scene_baselines WHERE user_id = ?", (user_id,))
        self.db.execute("DELETE FROM scene_baselines WHERE user_id = ?", (user_id,))
        return len(rows)
