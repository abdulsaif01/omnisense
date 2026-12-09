import base64
import io
import hashlib
import re
import uuid
from datetime import datetime
from typing import List, Dict, Any, Optional
from PIL import Image


class VisionEngine:
    _model: Optional[Any] = None

    LABEL_SYNONYMS = {
        "cell phone": ["phone", "smartphone", "mobile", "mobile phone", "iphone", "android"],
        "cup": ["mug", "coffee mug", "coffee cup", "tea cup", "tumbler"],
        "wine glass": ["glass", "water glass"],
        "couch": ["sofa", "settee"],
        "dining table": ["table", "desk", "study table", "work desk"],
        "handbag": ["bag", "purse", "tote"],
        "backpack": ["bag", "rucksack", "school bag", "pack"],
        "laptop": ["computer", "notebook", "macbook"],
        "tv": ["television", "monitor", "screen"],
        "refrigerator": ["fridge", "freezer"],
        "potted plant": ["plant", "flowerpot"],
        "bottle": ["water bottle", "flask"],
        "remote": ["remote control", "tv remote"],
        "person": ["people", "someone", "anyone", "man", "woman", "human"],
        "chair": ["seat", "stool"],
        "book": ["notebook", "novel"],
        "knife": ["knives"],
    }

    @staticmethod
    def _singularize(token: str) -> str:
        t = token.lower().strip()
        if t == "knives":
            return "knife"
        if len(t) > 3 and t.endswith("es") and not t.endswith("sses"):
            return t[:-2]
        if len(t) > 3 and t.endswith("s") and not t.endswith("ss"):
            return t[:-1]
        return t

    @classmethod
    def matches_query_label(cls, query: str, label: str) -> bool:
        import re
        q_lower = query.lower()
        l_lower = label.lower()
        if l_lower and l_lower in q_lower:
            return True
        q_tokens = {cls._singularize(t) for t in re.findall(r"[a-z0-9]+", q_lower)}
        if cls._singularize(l_lower) in q_tokens:
            return True
        for syn in cls.LABEL_SYNONYMS.get(l_lower, []):
            if syn in q_lower or cls._singularize(syn) in q_tokens:
                return True
        return False

    @classmethod
    def find_matching_objects(cls, query: str, objects: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
        matches = [o for o in objects if cls.matches_query_label(query, o.get("label", ""))]
        matches.sort(key=lambda o: float(o.get("confidence", 0.0)), reverse=True)
        return matches

    @staticmethod
    def describe_proximity(bbox: Dict[str, Any]) -> str:
        area = abs(float(bbox.get("right", 0.0)) - float(bbox.get("left", 0.0))) * abs(
            float(bbox.get("bottom", 0.0)) - float(bbox.get("top", 0.0))
        )
        if area >= 0.22:
            return "very close"
        if area >= 0.06:
            return "within reach"
        return "further back"

    @classmethod
    def answer_object_query(cls, query: str, objects: List[Dict[str, Any]]) -> Optional[str]:
        q_lower = query.lower()
        is_count = "how many" in q_lower
        matches = cls.find_matching_objects(query, objects)
        if not matches:
            if is_count and re.search(r"\b(?:objects?|items?|things?)\b", q_lower) and objects:
                summary = ", ".join(f"a {o.get('label', 'object')}" for o in objects[:4])
                return f"I count {len(objects)} object{'' if len(objects) == 1 else 's'}: {summary}."
            if re.search(
                r"\b(?:what object|what thing|what item|identify this|what is this|what is that|describe this|tell me what)\b",
                q_lower,
            ) and objects:
                ranked = sorted(
                    objects,
                    key=lambda o: abs(
                        float(o.get("boundingBox", {}).get("right", 0)) - float(o.get("boundingBox", {}).get("left", 0))
                    )
                    * abs(
                        float(o.get("boundingBox", {}).get("bottom", 0)) - float(o.get("boundingBox", {}).get("top", 0))
                    )
                    * float(o.get("confidence", 0.5)),
                    reverse=True,
                )
                top = ranked[0]
                loc = top.get("spatialLocation", "in front of you")
                prox = cls.describe_proximity(top.get("boundingBox", {}))
                others = list(dict.fromkeys(o["label"] for o in ranked[1:] if o.get("label") != top.get("label")))[:3]
                extra = f" I also see {', '.join(others)}." if others else ""
                return f"This looks like a {top['label']} {loc} ({prox}).{extra}"
            if is_count:
                if objects:
                    names = ", ".join(dict.fromkeys(o.get("label", "object") for o in objects))
                    return f"I count zero matching items, though I see: {names}."
                return "I count zero matching objects in the current view."
            return None
        if is_count:
            count = len(matches)
            lbl = matches[0]["label"]
            locs = ", and ".join(m.get("spatialLocation", "in front of you") for m in matches[:4])
            return f"I count {count} {lbl}{'' if count == 1 else 's'}: {locs}."
        top = matches[0]
        prox = cls.describe_proximity(top.get("boundingBox", {}))
        loc = top.get("spatialLocation", "in front of you")
        if len(matches) > 1:
            return (
                f"I found {len(matches)} {top['label']}s; the clearest is located {loc} ({prox}), "
                f"with {len(matches) - 1} more in view."
            )
        return f"The {top['label']} is located {loc} ({prox})."

    @classmethod
    def get_model(cls):
        if cls._model is None:
            from ultralytics import YOLO
            # Load lightweight YOLOv8 nano pretrained model
            cls._model = YOLO('yolov8n.pt')
        return cls._model

    @classmethod
    def calculate_spatial_location(cls, left: float, top: float, right: float, bottom: float) -> str:
        center_x = (left + right) / 2.0
        center_y = (top + bottom) / 2.0

        if center_x < 0.33:
            h = "left"
        elif center_x > 0.66:
            h = "right"
        else:
            h = "center"

        if center_y < 0.33:
            v = "upper"
        elif center_y > 0.66:
            v = "lower"
        else:
            v = "center"

        if h == "center" and v == "center":
            return "directly in front of you"
        elif h == "center":
            return f"directly ahead in the {v} area"
        elif v == "center":
            return f"slightly to your {h}"
        else:
            return f"to your {v} {h}"

    @classmethod
    def process_multimodal_image(cls, image_b64: Optional[str], query: str = "") -> Dict[str, Any]:
        """
        Processes image frame dynamically using YOLOv8 object detector and EasyOCR.
        Extracts bounding boxes, labels, confidence scores, spatial directions, and text.
        """
        request_id = f"req_{uuid.uuid4().hex[:8]}"
        timestamp = datetime.now().isoformat()

        if not image_b64 or not image_b64.strip():
            print(f"[VISION PIPELINE] [{request_id}] Error: No image data provided.")
            return {
                "request_id": request_id,
                "timestamp": timestamp,
                "success": False,
                "error": "No image data provided.",
                "objects": [],
                "text": [],
                "ocr_analysis": {"category": "none", "summary": "No image was provided."},
                "scene": "Unable to analyze image: No image was provided.",
                "image_info": None,
                "image_dependent": True
            }

        try:
            clean_b64 = image_b64
            if "," in clean_b64:
                clean_b64 = clean_b64.split(",", 1)[1]

            image_bytes = base64.b64decode(clean_b64)
            size_bytes = len(image_bytes)
            image_hash = hashlib.sha256(image_bytes).hexdigest()[:12]
            
            from PIL import ImageOps
            raw_img = Image.open(io.BytesIO(image_bytes)).convert("RGB")
            # Auto-rotate photo based on camera EXIF orientation tag
            img = ImageOps.exif_transpose(raw_img)
            width, height = img.size

            print("[2] Image received")
            print(f"[IMAGE] request_id={request_id}")
            print(f"[IMAGE] type=image/jpeg")
            print(f"[IMAGE] size={size_bytes} bytes")
            print(f"[IMAGE] dimensions={width}x{height}")
            print("[3] Image decoded")

            image_info = {
                "hash": image_hash,
                "width": width,
                "height": height,
                "size_bytes": size_bytes,
                "timestamp": timestamp
            }

            print(f"[VISION PIPELINE] [{request_id}] Processing frame: {width}x{height}, {size_bytes} bytes, hash={image_hash}")

            # 1. Object Detection using YOLOv8 with calibrated 0.15 confidence threshold
            print("[4] Model loaded")
            model = cls.get_model()
            print("[5] Model inference started")
            results = model.predict(img, conf=0.15, verbose=False)
            print("[6] Model inference completed")

            detections = []
            if results and len(results) > 0:
                boxes = results[0].boxes
                for box in boxes:
                    cls_id = int(box.cls[0].item())
                    label = model.names[cls_id]
                    conf = float(box.conf[0].item())
                    
                    xyxy = box.xyxy[0].tolist()
                    x1, y1, x2, y2 = xyxy
                    
                    left = round(max(0.0, x1 / width), 3)
                    top = round(max(0.0, y1 / height), 3)
                    right = round(min(1.0, x2 / width), 3)
                    bottom = round(min(1.0, y2 / height), 3)

                    spatial_loc = cls.calculate_spatial_location(left, top, right, bottom)

                    detections.append({
                        "name": label,
                        "label": label,
                        "confidence": round(conf, 2),
                        "boundingBox": {
                            "left": left,
                            "top": top,
                            "right": right,
                            "bottom": bottom
                        },
                        "spatialLocation": spatial_loc
                    })
            
            print(f"[7] Objects detected: {len(detections)}")

            # 2. Text extraction using EasyOCR
            from services.ocr_engine import OCREngine
            text_lines = OCREngine.extract_lines(clean_b64)
            ocr_analysis = OCREngine.parse_text_lines(text_lines, query)

            # 3. Dynamic Scene Description Assembly
            scene_parts = []
            if detections:
                obj_descs = [f"a {d['label']} {d['spatialLocation']}" for d in detections]
                scene_parts.append(f"Detected: {', '.join(obj_descs)}.")
                if text_lines:
                    snippet = " ".join(text_lines[:4])
                    scene_parts.append(f"Extracted text: '{snippet}'.")
            elif text_lines:
                snippet = " ".join(text_lines[:4])
                scene_parts.append(f"No objects detected. Extracted text from image: '{snippet}'.")
            else:
                scene_parts.append("No objects or text detected in current camera view.")

            scene_text = " ".join(scene_parts)

            result = {
                "request_id": request_id,
                "timestamp": timestamp,
                "success": True,
                "model_used": "YOLOv8n + EasyOCR",
                "model_request_status": "SUCCESS",
                "image_info": image_info,
                "objects": detections,
                "text": text_lines,
                "ocr_analysis": ocr_analysis,
                "scene": scene_text,
                "image_dependent": True
            }

            print(f"[VISION PIPELINE] [{request_id}] Complete: {len(detections)} objects, {len(text_lines)} text lines.")
            return result

        except Exception as e:
            import traceback
            print(f"[VISION PIPELINE ERROR] [{request_id}] Object detection exception: {e}\n{traceback.format_exc()}")
            return {
                "request_id": request_id,
                "timestamp": timestamp,
                "success": False,
                "model_used": "YOLOv8n + EasyOCR",
                "model_request_status": "FAILED",
                "error": str(e),
                "objects": [],
                "text": [],
                "ocr_analysis": {"category": "none", "summary": "Vision processing failed."},
                "scene": "Unable to analyze the current image. Please try capturing the image again.",
                "image_info": None,
                "image_dependent": True
            }

    @classmethod
    def process_image(cls, image_b64: Optional[str], query: str) -> List[Dict[str, Any]]:
        """Legacy helper returning detections list"""
        res = cls.process_multimodal_image(image_b64, query)
        return res.get("objects", [])

    @staticmethod
    def generate_scene_text(detections: List[Dict[str, Any]]) -> str:
        if not detections:
            return "No distinct objects were detected in the view."
        
        high_conf = []
        low_conf = []
        for d in detections:
            desc = f"a {d['label']} {d.get('spatialLocation', 'in front of you')}"
            if d['confidence'] >= 0.50:
                high_conf.append(desc)
            else:
                low_conf.append(f"what appears to be {desc}")
        
        parts = []
        if high_conf:
            parts.append(f"I can clearly see {', '.join(high_conf)}.")
        if low_conf:
            parts.append(f"Additionally, I see {', '.join(low_conf)}.")
        
        return " ".join(parts)

    @staticmethod
    def describe_lighting_and_colors(image_b64: Optional[str]) -> str:
        """Evaluates ambient brightness and center-region dominant color from base64 image."""
        if not image_b64:
            return "No camera image was provided to check lighting or colors."
        try:
            payload = image_b64.split(",", 1)[1] if "," in image_b64 else image_b64
            im = Image.open(io.BytesIO(base64.b64decode(payload))).convert("RGB").resize((48, 48))
            pixels = list(im.getdata())
            mean_lum = sum(0.299 * r + 0.587 * g + 0.114 * b for r, g, b in pixels) / len(pixels)
            if mean_lum < 28:
                lighting = "very dark (lights appear off or camera is covered)"
            elif mean_lum < 70:
                lighting = "dimly lit"
            elif mean_lum < 165:
                lighting = "moderately lit"
            else:
                lighting = "brightly lit"

            cr = cg = cb = cnt = 0
            for y in range(16, 32):
                for x in range(16, 32):
                    r, g, b = pixels[y * 48 + x]
                    cr += r
                    cg += g
                    cb += b
                    cnt += 1
            r, g, b = (cr / cnt) / 255.0, (cg / cnt) / 255.0, (cb / cnt) / 255.0
            mx, mn = max(r, g, b), min(r, g, b)
            d = mx - mn
            sat = 0.0 if mx == 0 else d / mx
            if mx < 0.18:
                color = "black"
            elif sat < 0.15:
                color = "white" if mx > 0.78 else "gray"
            else:
                if mx == r:
                    hue = 60.0 * (((g - b) / d) % 6.0)
                elif mx == g:
                    hue = 60.0 * (((b - r) / d) + 2.0)
                else:
                    hue = 60.0 * (((r - g) / d) + 4.0)
                if hue < 0:
                    hue += 360.0
                if hue < 18 or hue >= 342:
                    color = "pink" if (mx > 0.72 and sat < 0.55) else "red"
                elif hue < 45:
                    color = "brown" if mx < 0.45 else "orange"
                elif hue < 70:
                    color = "yellow"
                elif hue < 155:
                    color = "green"
                elif hue < 195:
                    color = "teal"
                elif hue < 260:
                    color = "blue"
                elif hue < 315:
                    color = "purple"
                else:
                    color = "pink"
            return f"The scene looks {lighting}, and the center area appears mostly {color}."
        except Exception:
            return "Unable to inspect lighting and colors from the current frame."

