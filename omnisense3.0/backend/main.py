"""
OmniSense Multimodal Assistant Backend API
FastAPI backend server for real-time intent classification, visual object detection,
OCR parsing, persistent visual memory, expiry intelligence, temporal change detection,
and multi-step task guidance.
"""

import os
import sys
import time
from typing import Optional
from fastapi import FastAPI, HTTPException, Request
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import FileResponse

# Ensure backend root is in sys.path
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from database import BackendDatabase
from schemas import (
    QueryRequest,
    QueryResponse,
    MemoryStoreRequest,
    MemoryRetrieveRequest,
    ExpiryCheckRequest,
    ExpiryStoreRequest,
    ChangeBaselineRequest,
    TaskAdvanceRequest,
    PrivacyClearRequest,
)
from services.intent_classifier import IntentClassifierService
from services.vision_engine import VisionEngine
from services.ocr_engine import OCREngine
from services.memory_engine import VisualMemoryEngineService
from services.expiry_engine import ExpiryEngineService
from services.change_detector import ChangeDetectionService
from services.task_engine import TaskEngineService

app = FastAPI(
    title="OmniSense Research & Inference Backend API",
    description="Backend service providing real-time multimodal intent routing and perception engines.",
    version="2.0.0",
)

# Enable CORS for local Flutter apps, emulators, and web clients
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

# Instantiate persistent SQLite database & ML/Perception Services
db = BackendDatabase()
intent_service = IntentClassifierService()
memory_service = VisualMemoryEngineService(db=db)
expiry_service = ExpiryEngineService(db=db)
change_service = ChangeDetectionService(db=db)
task_service = TaskEngineService(db=db)

HAZARD_LABELS = {
    "chair", "couch", "dining table", "bed", "bench", "backpack",
    "suitcase", "handbag", "bottle", "cup", "potted plant", "bicycle",
    "dog", "cat", "person", "umbrella", "skateboard",
}


@app.middleware("http")
async def log_requests(request: Request, call_next):
    start_time = time.time()
    response = await call_next(request)
    duration = (time.time() - start_time) * 1000
    print(f"[API] {request.method} {request.url.path} - Status: {response.status_code} - {duration:.2f}ms")
    return response


@app.get("/")
def read_root():
    return {
        "status": "ok",
        "service": "OmniSense backend",
        "version": "2.0.0",
    }


@app.get("/apk")
def download_apk():
    project_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    apk_path = os.path.join(project_root, "build", "app", "outputs", "flutter-apk", "app-release.apk")
    if not os.path.exists(apk_path):
        raise HTTPException(status_code=404, detail="Release APK not found. Run `flutter build apk --release` first.")
    return FileResponse(
        path=apk_path,
        media_type="application/vnd.android.application.package-archive",
        filename="omnisense-release.apk",
    )


@app.get("/version")
@app.get("/api/v1/app/version")
def app_version():
    project_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    apk_path = os.path.join(project_root, "build", "app", "outputs", "flutter-apk", "app-release.apk")
    return {
        "version": "3.0.0",
        "apk_available": os.path.exists(apk_path),
        "apk_url": "/apk",
        "release_url": "https://github.com/abdulsaif01/omnisense/releases/latest",
    }


@app.get("/health")
def health_check():
    return {
        "status": "ok",
        "service": "OmniSense backend",
        "version": "2.0.0",
        "intent_model_loaded": intent_service.is_loaded,
        "persistent_db": os.path.basename(db.db_path),
        "services": [
            "intent_classification",
            "vision_detection",
            "ocr_reading",
            "visual_memory",
            "expiry_intelligence",
            "change_detection",
            "task_assistance",
        ],
    }


@app.post("/api/v1/query", response_model=QueryResponse)
async def process_multimodal_query(req: QueryRequest):
    """
    Primary pipeline entry point for user voice/text query & optional camera image.
    """
    query_text = req.query.strip() if req.query else "What is in front of me?"
    user_id = req.user_id or "default_user"
    scene_name = req.scene_name or "default"
    print(f"\n[BACKEND PIPELINE] Query='{query_text}' | Image={bool(req.image_b64)} | User={user_id}")

    try:
        # 1. Execute Vision + OCR if an image is provided
        if req.image_b64:
            vision_result = VisionEngine.process_multimodal_image(req.image_b64, query_text)
            if not vision_result.get("success"):
                error_msg = vision_result.get("error", "Vision processing failed.")
                return QueryResponse(
                    success=False,
                    intent="UNKNOWN",
                    response="Unable to analyze the current image. Please try again.",
                    data={
                        "request_id": vision_result.get("request_id", "req_unknown"),
                        "timestamp": vision_result.get("timestamp"),
                        "model_used": "YOLOv8n + EasyOCR",
                        "model_request_status": "FAILED",
                        "error": error_msg,
                        "image_dependent": True,
                    },
                    error=error_msg,
                )
        else:
            vision_result = {
                "request_id": f"req_{int(time.time() * 1000)}",
                "timestamp": None,
                "success": True,
                "image_info": None,
                "objects": [],
                "text": [],
                "ocr_analysis": {"category": "none", "summary": "No image provided."},
                "scene": "No camera image was provided.",
            }

        request_id = vision_result.get("request_id", "req_unknown")
        timestamp = vision_result.get("timestamp")
        image_info = vision_result.get("image_info")
        objects = vision_result.get("objects", [])
        text_lines = vision_result.get("text", [])
        ocr_analysis = vision_result.get("ocr_analysis", {})

        # 2. Intent Classification
        raw_intent, prob, conf = intent_service.classify(query_text)
        print(f"[MODEL] [{request_id}] Intent={raw_intent} (Conf={conf}, Prob={prob:.4f})")

        extra_data = {}
        response_text = ""

        # Check if OCR detected a validated expiry date (only prompt confirmation during reading intents)
        ocr_exp_date = ocr_analysis.get("extracted_expiry_date")
        if ocr_exp_date and raw_intent in ("DOCUMENT_READING", "MEDICINE_READING", "FOOD_LABEL_READING", "BILL_READING"):
            ocr_item = ocr_analysis.get("detected_item_name") or "Scanned Product"
            ocr_cat = ocr_analysis.get("category", "general")
            if req.confirm_save:
                saved_exp = expiry_service.store_expiry(
                    item=ocr_item,
                    category=ocr_cat,
                    expiry_date=ocr_exp_date,
                    source="OCR Confirmed",
                    user_id=user_id,
                )
                extra_data["auto_saved_expiry"] = saved_exp
            else:
                extra_data["pending_confirmation"] = {
                    "type": "confirm_expiry",
                    "item": ocr_item,
                    "category": ocr_cat,
                    "expiry_date": ocr_exp_date,
                    "raw_expiry_text": ocr_exp_date,
                    "source": "OCR Extraction",
                }

        # 3. Check if an active multi-step task should handle this turn
        active_task = task_service.get_active_task(user_id=user_id)
        q_lower = query_text.lower()
        is_task_continuation = active_task is not None and (
            raw_intent in ("TASK_ASSISTANCE", "ROUTINE_QUERY")
            or any(k in q_lower for k in ["next", "continue", "cancel", "stop task", "found it", "done"])
        )

        if raw_intent == "PRIVACY_REQUEST":
            mem_count = memory_service.clear_memories(user_id=user_id)
            exp_count = expiry_service.clear_expiry_items(user_id=user_id)
            base_count = change_service.clear_baselines(user_id=user_id)
            response_text = (
                f"Cleared {mem_count} visual memory record(s), {exp_count} expiry record(s), "
                f"and {base_count} scene baseline(s) for privacy."
            )
            extra_data["privacy_cleared"] = {
                "memories": mem_count,
                "expiry_items": exp_count,
                "baselines": base_count,
            }

        elif raw_intent in ("TASK_ASSISTANCE", "ROUTINE_QUERY") or is_task_continuation:
            task_out = task_service.start_or_advance_task(
                user_id=user_id,
                query=query_text,
                vision_result=vision_result,
                memory_service=memory_service,
                expiry_service=expiry_service,
            )
            response_text = task_out["response"]
            extra_data["task_state"] = task_out["task_state"]

        elif raw_intent == "APP_CONTROL":
            if any(k in q_lower for k in ["cancel", "reset", "stop task"]):
                cancel_out = task_service.cancel_task(user_id=user_id)
                response_text = cancel_out["response"]
            else:
                response_text = f"App control command '{query_text}' acknowledged."

        elif raw_intent == "MEMORY_STORE":
            mem_res = memory_service.extract_and_store_structured(
                query_text,
                vision_result,
                user_id=user_id,
                embedding=req.query_embedding,
            )
            response_text = mem_res["response"]
            extra_data["needs_clarification"] = mem_res.get("needs_clarification", False)
            if mem_res.get("pending_item"):
                extra_data["pending_item"] = mem_res["pending_item"]
            if mem_res.get("record"):
                extra_data["memory_record"] = mem_res["record"]
            if mem_res.get("deleted"):
                extra_data["deleted_memory_item"] = mem_res.get("deleted_item")

        elif raw_intent == "MEMORY_RETRIEVE":
            # Always query persistent visual memory DB first for memory retrieval commands.
            mem_ans = memory_service.retrieve_memory(
                query_text,
                user_id=user_id,
                query_embedding=req.query_embedding,
            )
            if "last recorded" in mem_ans.lower() or "remembered items are" in mem_ans.lower():
                response_text = mem_ans
            elif req.image_b64 and objects and not any(k in q_lower for k in ["remember", "list", "all", "previously", "recorded", "last"]):
                live_matches = VisionEngine.find_matching_objects(query_text, objects)
                if live_matches:
                    live_match = live_matches[0]
                    prox = VisionEngine.describe_proximity(live_match.get("boundingBox", {}))
                    response_text = f"I see your {live_match['label']} right now {live_match.get('spatialLocation', 'in front of you')} ({prox})."
                else:
                    response_text = mem_ans
            else:
                response_text = mem_ans

        elif raw_intent == "EXPIRY_QUERY":
            import re as _re
            del_exp_match = _re.search(
                r"^(?:delete|remove)\s+(?:my\s+|the\s+)?([a-z0-9\s]+?)(?:\s+from\s+expiry|\s+expiry|\s+medicine)?$",
                q_lower.strip().rstrip(".!?"),
            )
            if del_exp_match:
                target_item = del_exp_match.group(1).strip()
                del_exp_res = expiry_service.delete_expiry_item(target_item, user_id=user_id)
                response_text = del_exp_res["response"]
                if del_exp_res["deleted"]:
                    extra_data["deleted_expiry_item"] = del_exp_res["item"]
            else:
                detected_med = ocr_analysis.get("detected_item_name") if req.image_b64 else None
                verbal_stmt = expiry_service.extract_expiry_statement(
                    query_text,
                    detected_medicine_name=detected_med,
                )
                if verbal_stmt:
                    if verbal_stmt.get("needs_clarification"):
                        if req.image_b64 and ocr_exp_date:
                            med_name = verbal_stmt["item"]
                            if med_name.lower() in expiry_service.GENERIC_ITEM_WORDS and detected_med:
                                med_name = detected_med
                            saved = expiry_service.store_expiry(
                                item=med_name,
                                category="medicine",
                                expiry_date=ocr_exp_date,
                                source="OCR + Voice Registration",
                                user_id=user_id,
                            )
                            extra_data["auto_saved_expiry"] = saved
                            extra_data.pop("pending_confirmation", None)
                            response_text = (
                                f"Registered {saved['item']} expiring on {saved['expiry_date']}. "
                                f"Status: {saved['status'].replace('_', ' ')}."
                            )
                        else:
                            extra_data["needs_clarification"] = True
                            extra_data["pending_item"] = verbal_stmt["item"]
                            if verbal_stmt["raw_expiry_text"]:
                                response_text = (
                                    f"I heard you mention {verbal_stmt['item']}, but the expiry date '{verbal_stmt['raw_expiry_text']}' was unclear. "
                                    "Please repeat the exact expiry date."
                                )
                            else:
                                response_text = (
                                    f"What is the expiry date for {verbal_stmt['item']}? "
                                    "Please say the date, for example December 15, 2026."
                                )
                    elif verbal_stmt.get("is_generic_name") and not req.confirm_save:
                        extra_data["pending_confirmation"] = {
                            "type": "confirm_expiry",
                            "item": verbal_stmt["item"],
                            "category": verbal_stmt.get("category", "medicine"),
                            "expiry_date": verbal_stmt["expiry_date"],
                            "raw_expiry_text": verbal_stmt["raw_expiry_text"],
                            "source": "Voice Input",
                            "is_generic_name": True,
                        }
                        response_text = (
                            f"I heard this medicine expires on {verbal_stmt['expiry_date']}. "
                            "Tell me the medicine name to save it under that name, or say yes to save it as medicine."
                        )
                    else:
                        saved = expiry_service.store_expiry(
                            item=verbal_stmt["item"],
                            category=verbal_stmt.get("category", "general"),
                            expiry_date=verbal_stmt["expiry_date"],
                            source="Voice Registration",
                            user_id=user_id,
                        )
                        extra_data["auto_saved_expiry"] = saved
                        extra_data.pop("pending_confirmation", None)
                        response_text = (
                            f"Registered {saved['item']} expiring on {saved['expiry_date']}. "
                            f"Status: {saved['status'].replace('_', ' ')}."
                        )
                elif req.image_b64 and ocr_exp_date:
                    ocr_item = ocr_analysis.get("detected_item_name") or "Scanned Medicine"
                    saved = expiry_service.store_expiry(
                        item=ocr_item,
                        category=ocr_analysis.get("category", "medicine"),
                        expiry_date=ocr_exp_date,
                        source="OCR Registration",
                        user_id=user_id,
                    )
                    extra_data["auto_saved_expiry"] = saved
                    extra_data.pop("pending_confirmation", None)
                    response_text = (
                        f"Registered {saved['item']} with expiry date {saved['expiry_date']}. "
                        f"Status: {saved['status'].replace('_', ' ')}."
                    )
                else:
                    response_text = expiry_service.check_expiry(query_text, user_id=user_id)

        elif raw_intent == "CHANGE_DETECTION":
            if not req.image_b64:
                response_text = "Please capture a camera frame so I can compare it against your previous scene baseline."
            else:
                grid_sig = change_service.compute_grid_signature(req.image_b64)
                diff_result = change_service.compare_with_baseline(
                    user_id=user_id,
                    current_objects=objects,
                    current_grid_signature=grid_sig,
                    image_hash=image_info.get("hash") if image_info else None,
                    query=query_text,
                    scene_name=scene_name,
                )
                response_text = diff_result["summary"]
                extra_data["change_detection"] = diff_result

        elif raw_intent == "HAZARD_QUERY":
            if not req.image_b64:
                response_text = "No camera image was provided. Please capture a frame to check for obstacles."
            else:
                hazards = [o for o in objects if (o.get("label") or "").lower() in HAZARD_LABELS]
                hazards.sort(
                    key=lambda o: abs(float(o.get("boundingBox", {}).get("right", 0)) - float(o.get("boundingBox", {}).get("left", 0)))
                    * abs(float(o.get("boundingBox", {}).get("bottom", 0)) - float(o.get("boundingBox", {}).get("top", 0))),
                    reverse=True,
                )
                if hazards:
                    desc = ", ".join(
                        f"a {h['label']} {h.get('spatialLocation', 'ahead')} ({VisionEngine.describe_proximity(h.get('boundingBox', {}))})"
                        for h in hazards[:4]
                    )
                    response_text = f"Caution: potential obstacles detected in your path: {desc}."
                elif objects:
                    desc = ", ".join(f"a {o['label']} {o.get('spatialLocation', 'ahead')}" for o in objects)
                    response_text = f"No typical floor obstacles flagged, though I detect: {desc}. Please proceed carefully."
                else:
                    response_text = "No obstacles were detected in the current camera view. Please still proceed with caution."

        elif req.image_b64:
            if raw_intent == "OBJECT_IDENTIFICATION":
                obj_answer = VisionEngine.answer_object_query(query_text, objects)
                if obj_answer:
                    response_text = obj_answer
                else:
                    # Also check visual memory if the user asked "Can you find my wallet?" or "Where is my keys?"
                    mem_ans = memory_service.retrieve_memory(query_text, user_id=user_id, query_embedding=req.query_embedding)
                    if "last recorded" in mem_ans.lower():
                        response_text = mem_ans
                    elif objects:
                        obj_labels = ", ".join([f"{o['label']} ({o['spatialLocation']})" for o in objects])
                        response_text = f"In the current image, I detected: {obj_labels}."
                    else:
                        response_text = "No matching objects were detected in the current camera view."

            elif raw_intent in ["DOCUMENT_READING", "MEDICINE_READING", "FOOD_LABEL_READING", "BILL_READING"]:
                if text_lines:
                    response_text = ocr_analysis.get("summary", " ".join(text_lines[:4]))
                    if ocr_exp_date and not req.confirm_save:
                        response_text += f" Say yes if you want me to save the expiry date {ocr_exp_date}."
                else:
                    response_text = "No readable text was detected in the current image."

            elif raw_intent == "SCENE_DESCRIPTION":
                q_lower = query_text.lower()
                if any(k in q_lower for k in ["color", "colour", "light", "bright", "dark"]):
                    light_summary = VisionEngine.describe_lighting_and_colors(req.image_b64)
                    scene_part = vision_result.get("scene", "")
                    response_text = f"{light_summary} {scene_part}".strip() if objects else light_summary
                else:
                    response_text = vision_result.get("scene", "No objects or text detected in current image.")
                # Save initial baseline automatically if none exists yet
                if change_service.get_baseline(user_id=user_id, scene_name=scene_name) is None:
                    grid_sig = change_service.compute_grid_signature(req.image_b64)
                    change_service.save_baseline(
                        user_id=user_id,
                        objects=objects,
                        grid_signature=grid_sig,
                        image_hash=image_info.get("hash") if image_info else None,
                        scene_name=scene_name,
                    )
            else:
                if conf == "LOW":
                    extra_data["needs_clarification"] = True
                    response_text = (
                        "I did not understand your command clearly. "
                        "You can ask me to describe the scene, read text or medicine, remember an item, or check expiry dates."
                    )
                else:
                    response_text = vision_result.get("scene", f"Analyzed image for query '{query_text}'.")
        else:
            if raw_intent == "OBJECT_IDENTIFICATION":
                mem_ans = memory_service.retrieve_memory(query_text, user_id=user_id, query_embedding=req.query_embedding)
                if "last recorded" in mem_ans.lower():
                    response_text = mem_ans
                else:
                    response_text = "No camera image was provided, and that item is not in visual memory yet."
            elif raw_intent == "GENERAL_QUERY":
                response_text = (
                    "OmniSense can describe scenes, identify objects, read medicines, bills, and food labels, "
                    "remember personal item locations, track expiry dates, detect room changes, and guide you step by step."
                )
            elif conf == "LOW":
                extra_data["needs_clarification"] = True
                response_text = (
                    "I did not understand your command clearly. "
                    "Please repeat what you would like me to do."
                )
            else:
                response_text = "No camera image was provided. Please capture or select an image to analyze."

        data_payload = {
            "request_id": request_id,
            "timestamp": timestamp,
            "image_info": image_info,
            "model_used": "YOLOv8n + EasyOCR",
            "model_request_status": "SUCCESS",
            "objects": objects,
            "raw_model_response": {
                "detections": objects,
                "text_lines": text_lines,
            },
            "parsed_detection": {
                "objects": objects,
                "text_lines": text_lines,
                "scene": vision_result.get("scene"),
            },
            "ocr_analysis": ocr_analysis,
            "intent": raw_intent,
            "confidence": conf,
            "probability": prob,
            "image_dependent": bool(req.image_b64),
            **extra_data,
        }

        return QueryResponse(
            success=True,
            intent=raw_intent,
            response=response_text,
            data=data_payload,
            error=None,
        )

    except Exception as e:
        import traceback
        error_trace = traceback.format_exc()
        print(f"[BACKEND EXCEPTION ERROR] Processing failed: {e}\n{error_trace}")
        return QueryResponse(
            success=False,
            intent="UNKNOWN",
            response="Unable to analyze the current image. Please try capturing the image again.",
            data={
                "model_used": "YOLOv8n + EasyOCR",
                "model_request_status": "FAILED",
                "error": str(e),
                "image_dependent": bool(req.image_b64),
            },
            error=str(e),
        )


@app.post("/api/v1/intent")
async def classify_intent(req: QueryRequest):
    raw_intent, prob, conf = intent_service.classify(req.query)
    return {"intent": raw_intent, "probability": prob, "confidence": conf}


@app.post("/api/v1/vision/detect")
async def detect_objects(req: QueryRequest):
    detections = VisionEngine.process_image(req.image_b64, req.query)
    scene_text = VisionEngine.generate_scene_text(detections)
    return {"detections": detections, "scene_description": scene_text}


@app.post("/api/v1/ocr/read")
async def read_document(req: QueryRequest):
    return OCREngine.process_image_or_query(req.image_b64, req.query)


@app.post("/api/v1/memory/store")
async def store_memory(req: MemoryStoreRequest):
    record = memory_service.store_memory(
        object_name=req.object_name,
        user_defined_name=req.user_defined_name,
        location_context=req.location_context,
        description=req.description or "",
        confidence=req.confidence,
        embedding=req.embedding,
        user_id=req.user_id or "default_user",
    )
    return {"success": True, "record": record}


@app.post("/api/v1/memory/retrieve")
async def retrieve_memory(req: MemoryRetrieveRequest):
    result = memory_service.retrieve_memory(
        req.query,
        user_id=req.user_id or "default_user",
        query_embedding=req.query_embedding,
    )
    return {"success": True, "response": result}


@app.get("/api/v1/memory/list")
async def list_memories(user_id: str = "default_user"):
    items = memory_service.list_memories(user_id=user_id)
    return {"success": True, "count": len(items), "items": items}


@app.post("/api/v1/expiry/store")
async def store_expiry(req: ExpiryStoreRequest):
    try:
        record = expiry_service.store_expiry(
            item=req.item,
            category=req.category or "general",
            expiry_date=req.expiry_date,
            source=req.source or "manual",
            user_id=req.user_id or "default_user",
        )
        return {"success": True, "record": record}
    except ValueError as e:
        raise HTTPException(status_code=400, detail=str(e))


@app.post("/api/v1/expiry/check")
async def check_expiry(req: ExpiryCheckRequest):
    user_id = req.user_id or "default_user"
    if req.item and req.expiry_date:
        expiry_service.store_expiry(
            item=req.item,
            category=req.category or "general",
            expiry_date=req.expiry_date,
            source="api",
            user_id=user_id,
        )
    result = expiry_service.check_expiry(req.query or req.item or "all", user_id=user_id)
    return {"success": True, "response": result}


@app.get("/api/v1/expiry/list")
async def list_expiry(user_id: str = "default_user"):
    items = expiry_service.list_expiry_items(user_id=user_id)
    return {"success": True, "count": len(items), "items": items}


@app.get("/api/v1/expiry/expiring-soon")
async def get_expiring_soon(days: int = 7, user_id: str = "default_user"):
    items = expiry_service.get_expiring_soon(days=days, user_id=user_id)
    return {"success": True, "count": len(items), "items": items}


@app.post("/api/v1/change/baseline")
async def save_change_baseline(req: ChangeBaselineRequest):
    user_id = req.user_id or "default_user"
    scene_name = req.scene_name or "default"
    objects = req.objects or []
    image_hash = None
    if req.image_b64:
        vision_res = VisionEngine.process_multimodal_image(req.image_b64, "Save baseline")
        if not objects:
            objects = vision_res.get("objects", [])
        if vision_res.get("image_info"):
            image_hash = vision_res["image_info"].get("hash")
    grid_sig = change_service.compute_grid_signature(req.image_b64)
    saved = change_service.save_baseline(
        user_id=user_id,
        objects=objects,
        grid_signature=grid_sig,
        image_hash=image_hash,
        scene_name=scene_name,
    )
    return {"success": True, "baseline": saved}


@app.post("/api/v1/change/compare")
async def compare_change_baseline(req: ChangeBaselineRequest):
    user_id = req.user_id or "default_user"
    scene_name = req.scene_name or "default"
    objects = req.objects or []
    image_hash = None
    if req.image_b64:
        vision_res = VisionEngine.process_multimodal_image(req.image_b64, "Compare baseline")
        if not objects:
            objects = vision_res.get("objects", [])
        if vision_res.get("image_info"):
            image_hash = vision_res["image_info"].get("hash")
    grid_sig = change_service.compute_grid_signature(req.image_b64)
    result = change_service.compare_with_baseline(
        user_id=user_id,
        current_objects=objects,
        current_grid_signature=grid_sig,
        image_hash=image_hash,
        scene_name=scene_name,
    )
    return {"success": True, **result}


@app.post("/api/v1/task/advance")
async def advance_task(req: TaskAdvanceRequest):
    user_id = req.user_id or "default_user"
    if req.action == "cancel":
        return {"success": True, **task_service.cancel_task(user_id=user_id)}
    vision_res = VisionEngine.process_multimodal_image(req.image_b64, req.query) if req.image_b64 else None
    out = task_service.start_or_advance_task(
        user_id=user_id,
        query=req.query,
        vision_result=vision_res,
        memory_service=memory_service,
        expiry_service=expiry_service,
    )
    return {"success": True, **out}


@app.post("/api/v1/task/cancel")
async def cancel_task(req: PrivacyClearRequest):
    return {"success": True, **task_service.cancel_task(user_id=req.user_id or "default_user")}


@app.get("/api/v1/task/active")
async def get_active_task(user_id: str = "default_user"):
    return {"success": True, "task": task_service.get_active_task(user_id=user_id)}


@app.post("/api/v1/privacy/clear")
async def clear_privacy_data(req: PrivacyClearRequest):
    user_id = req.user_id or "default_user"
    scope = (req.scope or "all").lower()
    cleared = {}
    if scope in ("all", "memory"):
        cleared["memories"] = memory_service.clear_memories(user_id=user_id)
    if scope in ("all", "expiry"):
        cleared["expiry_items"] = expiry_service.clear_expiry_items(user_id=user_id)
    if scope in ("all", "baselines"):
        cleared["baselines"] = change_service.clear_baselines(user_id=user_id)
    return {"success": True, "cleared": cleared}


if __name__ == "__main__":
    import uvicorn
    import socket
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("8.8.8.8", 80))
        pc_ip = s.getsockname()[0]
        s.close()
    except Exception:
        pc_ip = "192.168.131.25"
    print(f"[OMNISENSE BACKEND] Starting server on 0.0.0.0:8000 (Active PC Wi-Fi IP: {pc_ip})")
    print("[OMNISENSE BACKEND] Health Check URL (Local): http://127.0.0.1:8000/health")
    print(f"[OMNISENSE BACKEND] Health Check URL (LAN):   http://{pc_ip}:8000/health")
    print(f"[OMNISENSE BACKEND] Download APK on Phone:    http://{pc_ip}:8000/apk")
    uvicorn.run("main:app", host="0.0.0.0", port=8000, reload=False)
