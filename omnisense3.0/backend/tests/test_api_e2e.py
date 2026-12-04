"""
End-to-end integration tests for the OmniSense FastAPI backend:
- Persistent SQLite visual memory & cosine similarity retrieval
- Persistent SQLite expiry date parsing & expiring-soon alerts
- Real YOLOv8n object detection on bus.jpg
- Real EasyOCR text extraction & medicine/expiry parsing
- Temporal change detection (added, removed, moved, visual diff)
- Multi-step task state machine
- Privacy wipe
"""

import base64
import io
import os
import sys
from datetime import date, timedelta
from fastapi.testclient import TestClient
from PIL import Image, ImageDraw, ImageFont

BACKEND_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROJECT_ROOT = os.path.dirname(BACKEND_DIR)
sys.path.insert(0, BACKEND_DIR)

from database import BackendDatabase
from services.memory_engine import VisualMemoryEngineService
from services.expiry_engine import ExpiryEngineService
from services.change_detector import ChangeDetectionService
import main as backend_main


def _encode_image_b64(img: Image.Image) -> str:
    buf = io.BytesIO()
    img.save(buf, format="JPEG")
    return base64.b64encode(buf.getvalue()).decode("utf-8")


def _make_text_label_image(lines: list[str]) -> str:
    img = Image.new("RGB", (640, 260), color=(255, 255, 255))
    draw = ImageDraw.Draw(img)
    try:
        font = ImageFont.truetype("arial.ttf", 32)
    except Exception:
        font = ImageFont.load_default()
    y = 30
    for line in lines:
        draw.text((30, y), line, fill=(0, 0, 0), font=font)
        y += 55
    return _encode_image_b64(img)


def test_persistent_memory_and_cosine_similarity(tmp_path):
    db_file = str(tmp_path / "test_mem.db")
    db1 = BackendDatabase(db_file)
    mem1 = VisualMemoryEngineService(db=db1)
    mem1.store_memory(
        object_name="keys",
        user_defined_name="office keys",
        location_context="on the study desk",
        embedding=[0.8, 0.2, 0.1, 0.0],
        user_id="u1",
    )

    # Simulate backend server restart by instantiating a brand new DB/service object
    db2 = BackendDatabase(db_file)
    mem2 = VisualMemoryEngineService(db=db2)
    ans = mem2.retrieve_memory("Where are my office keys?", user_id="u1")
    assert "study desk" in ans

    # Cosine similarity retrieval without matching keyword
    sim_ans = mem2.retrieve_memory(
        "unlabeled item",
        user_id="u1",
        query_embedding=[0.81, 0.19, 0.1, 0.0],
    )
    assert "office keys" in sim_ans
    assert "study desk" in sim_ans


def test_persistent_expiry_parsing_and_alerts(tmp_path):
    db_file = str(tmp_path / "test_exp.db")
    db1 = BackendDatabase(db_file)
    exp1 = ExpiryEngineService(db=db1)

    soon_date = (date.today() + timedelta(days=3)).isoformat()
    exp1.store_expiry("Milk Carton", "food_label", soon_date, user_id="u1")
    exp1.store_expiry("Paracetamol 500mg", "medicine", "12/2027", user_id="u1")

    # Simulate restart
    db2 = BackendDatabase(db_file)
    exp2 = ExpiryEngineService(db=db2)
    soon = exp2.get_expiring_soon(days=7, user_id="u1")
    assert len(soon) == 1
    assert soon[0]["item"] == "Milk Carton"

    msg = exp2.check_expiry("What expires soon?", user_id="u1")
    assert "Milk Carton" in msg


def test_change_detection_added_removed_moved(tmp_path):
    db_file = str(tmp_path / "test_change.db")
    cd = ChangeDetectionService(db=BackendDatabase(db_file))

    img_a = Image.new("RGB", (128, 128), color=(220, 220, 220))
    sig_a = cd.compute_grid_signature(_encode_image_b64(img_a))
    base_objs = [
        {"label": "bottle", "spatialLocation": "slightly to your left", "boundingBox": {"left": 0.1, "top": 0.4, "right": 0.25, "bottom": 0.7}},
        {"label": "cup", "spatialLocation": "directly in front of you", "boundingBox": {"left": 0.4, "top": 0.4, "right": 0.55, "bottom": 0.6}},
    ]
    res1 = cd.compare_with_baseline("u1", base_objs, sig_a)
    assert res1["has_baseline"] is False

    img_b = Image.new("RGB", (128, 128), color=(60, 60, 60))
    sig_b = cd.compute_grid_signature(_encode_image_b64(img_b))
    cur_objs = [
        {"label": "bottle", "spatialLocation": "slightly to your right", "boundingBox": {"left": 0.75, "top": 0.4, "right": 0.9, "bottom": 0.7}},
        {"label": "cell phone", "spatialLocation": "directly in front of you", "boundingBox": {"left": 0.4, "top": 0.4, "right": 0.55, "bottom": 0.6}},
    ]
    res2 = cd.compare_with_baseline("u1", cur_objs, sig_b)
    assert res2["has_baseline"] is True
    assert "cell phone" in res2["added"]
    assert "cup" in res2["removed"]
    assert len(res2["moved"]) == 1
    assert res2["moved"][0]["label"] == "bottle"
    assert res2["visual_diff_score"] > 0.4


def test_fastapi_e2e_pipeline(tmp_path):
    # Isolate backend DB for E2E test
    test_db = BackendDatabase(str(tmp_path / "e2e.db"))
    backend_main.db = test_db
    backend_main.memory_service = VisualMemoryEngineService(db=test_db)
    backend_main.expiry_service = ExpiryEngineService(db=test_db)
    backend_main.change_service = ChangeDetectionService(db=test_db)
    from services.task_engine import TaskEngineService
    backend_main.task_service = TaskEngineService(db=test_db)

    client = TestClient(backend_main.app)

    # 1. Health check
    h = client.get("/health")
    assert h.status_code == 200
    h_json = h.json()
    assert h_json["status"] == "ok"
    assert "change_detection" in h_json["services"]
    assert "task_assistance" in h_json["services"]

    # 2. YOLOv8 detection on bus.jpg
    bus_path = os.path.join(PROJECT_ROOT, "bus.jpg")
    with open(bus_path, "rb") as f:
        bus_b64 = base64.b64encode(f.read()).decode("utf-8")

    q_vision = client.post("/api/v1/query", json={"query": "What is in front of me?", "image_b64": bus_b64, "user_id": "e2e_user"})
    assert q_vision.status_code == 200
    qj = q_vision.json()
    assert qj["success"] is True
    assert len(qj["data"]["objects"]) > 0

    # 3. EasyOCR medicine + automatic expiry persistence
    med_b64 = _make_text_label_image(["Paracetamol 500mg Tablet", "EXP 12/2027"])
    q_ocr = client.post("/api/v1/query", json={"query": "Read this medicine label", "image_b64": med_b64, "user_id": "e2e_user"})
    assert q_ocr.status_code == 200
    ocr_json = q_ocr.json()
    assert ocr_json["success"] is True
    assert len(ocr_json["data"]["raw_model_response"]["text_lines"]) >= 1

    # 4. /api/v1/ocr/read endpoint (previously broken)
    ocr_direct = client.post("/api/v1/ocr/read", json={"query": "Read label", "image_b64": med_b64})
    assert ocr_direct.status_code == 200
    assert ocr_direct.json()["category"] in ("medicine", "general_document")

    # 5. Multi-step task assistance flow
    t1 = client.post("/api/v1/query", json={"query": "Help me find my bottle", "user_id": "e2e_user"})
    assert t1.status_code == 200
    t1_json = t1.json()
    assert t1_json["data"]["task_state"]["is_complete"] is False

    t2 = client.post("/api/v1/task/advance", json={"query": "cancel task", "user_id": "e2e_user", "action": "cancel"})
    assert t2.status_code == 200
    assert t2.json()["cancelled"] is True

    # 6. Memory store + retrieve + privacy clear
    client.post("/api/v1/memory/store", json={
        "object_name": "wallet",
        "user_defined_name": "leather wallet",
        "location_context": "nightstand",
        "user_id": "e2e_user",
    })
    mem_get = client.post("/api/v1/memory/retrieve", json={"query": "Where is my wallet?", "user_id": "e2e_user"})
    assert "nightstand" in mem_get.json()["response"]

    priv = client.post("/api/v1/privacy/clear", json={"user_id": "e2e_user", "scope": "all"})
    assert priv.status_code == 200
    assert priv.json()["cleared"]["memories"] >= 1


def test_voice_expiry_confirmation_and_remember_me_flows(tmp_path):
    from services.ocr_engine import OCREngine
    from services.task_engine import TaskEngineService

    test_db = BackendDatabase(str(tmp_path / "voice_flows.db"))
    backend_main.db = test_db
    backend_main.memory_service = VisualMemoryEngineService(db=test_db)
    backend_main.expiry_service = ExpiryEngineService(db=test_db)
    backend_main.change_service = ChangeDetectionService(db=test_db)
    backend_main.task_service = TaskEngineService(db=test_db)

    client = TestClient(backend_main.app)

    # Reject noisy OCR false positives like "Date 88"
    noisy = OCREngine.parse_text_lines(["152%", "Date 88"])
    assert noisy["extracted_expiry_date"] is None

    # Verbal natural-language expiry with clear medicine name saves immediately and returns dynamic status
    v1 = client.post("/api/v1/query", json={"query": "My paracetamol expires on 20 January 2027", "user_id": "v_user"})
    assert v1.status_code == 200
    v1_j = v1.json()
    assert v1_j["intent"] == "EXPIRY_QUERY"
    assert "paracetamol" in v1_j["response"].lower()
    assert "2027-01-20" in v1_j["response"]
    assert len(backend_main.expiry_service.list_expiry_items(user_id="v_user")) == 1

    # Retrieval by voice ("When does my Paracetamol expire?", "Tell me the expiry date of the medicine I registered")
    v_ret = client.post("/api/v1/query", json={"query": "When does my Paracetamol expire?", "user_id": "v_user"})
    assert "2027-01-20" in v_ret.json()["response"]
    v_reg = client.post("/api/v1/query", json={"query": "Tell me the expiry date of the medicine I registered.", "user_id": "v_user"})
    assert "2027-01-20" in v_reg.json()["response"]

    # Expired, 7-day, and 30-day status categories + generic expiry confirmation
    v_gen = client.post("/api/v1/query", json={"query": "This medicine expires on 15 December 2026", "user_id": "v_user"})
    assert v_gen.status_code == 200
    assert v_gen.json()["data"]["pending_confirmation"]["is_generic_name"] is True

    yesterday = (date.today() - timedelta(days=2)).isoformat()
    in_5_days = (date.today() + timedelta(days=5)).isoformat()
    in_20_days = (date.today() + timedelta(days=20)).isoformat()
    backend_main.expiry_service.store_expiry("Yogurt", "food_label", yesterday, user_id="v_user")
    backend_main.expiry_service.store_expiry("Eye Drops", "medicine", in_5_days, user_id="v_user")
    backend_main.expiry_service.store_expiry("Cough Syrup", "medicine", in_20_days, user_id="v_user")

    exp_q = client.post("/api/v1/query", json={"query": "Is any of my medicine expired?", "user_id": "v_user"})
    assert "yogurt" in exp_q.json()["response"].lower()
    assert "expired" in exp_q.json()["response"].lower()
    soon_q = client.post("/api/v1/query", json={"query": "Which medicines are expiring soon?", "user_id": "v_user"})
    assert "eye drops" in soon_q.json()["response"].lower()
    assert "cough syrup" in soon_q.json()["response"].lower()

    # Remember Me: "Remember that I kept my keys on the study table" -> retrieve -> "I moved my keys to the bedroom" -> retrieve
    m_save = client.post("/api/v1/query", json={"query": "Remember that I kept my keys on the study table.", "user_id": "v_user"})
    assert m_save.status_code == 200
    assert m_save.json()["intent"] == "MEMORY_STORE"
    assert "study table" in m_save.json()["response"].lower()

    m_get1 = client.post("/api/v1/query", json={"query": "Where are my keys?", "user_id": "v_user"})
    assert m_get1.json()["intent"] == "MEMORY_RETRIEVE"
    assert "study table" in m_get1.json()["response"].lower()

    m_move = client.post("/api/v1/query", json={"query": "I moved my keys to the bedroom.", "user_id": "v_user"})
    assert m_move.json()["intent"] == "MEMORY_STORE"
    assert "bedroom" in m_move.json()["response"].lower()

    m_get2 = client.post("/api/v1/query", json={"query": "Where did I keep my keys?", "user_id": "v_user"})
    assert "bedroom" in m_get2.json()["response"].lower()

    m_list = client.post("/api/v1/query", json={"query": "What items did I ask you to remember?", "user_id": "v_user"})
    assert m_list.json()["intent"] == "MEMORY_RETRIEVE"
    assert "keys" in m_list.json()["response"].lower()

    # Unclear memory without location asks clarification rather than saving garbage
    m_unclear = client.post("/api/v1/query", json={"query": "Remember where I kept my wallet", "user_id": "v_user"})
    assert m_unclear.status_code == 200
    assert m_unclear.json()["intent"] == "MEMORY_STORE"
    assert m_unclear.json()["data"]["needs_clarification"] is True

    # Unregistered item & medicine error handling
    no_item = client.post("/api/v1/query", json={"query": "Where is my passport?", "user_id": "v_user"})
    assert "not recorded" in no_item.json()["response"].lower()
    no_med = client.post("/api/v1/query", json={"query": "When does Ibuprofen expire?", "user_id": "v_user"})
    assert "no expiry record" in no_med.json()["response"].lower()

    # Save "Remember this" with bus.jpg (real YOLO detections)
    bus_path = os.path.join(PROJECT_ROOT, "bus.jpg")
    with open(bus_path, "rb") as f:
        bus_b64 = base64.b64encode(f.read()).decode("utf-8")
    m_cam = client.post("/api/v1/query", json={"query": "Remember this.", "image_b64": bus_b64, "user_id": "v_user"})
    assert m_cam.status_code == 200
    assert m_cam.json()["data"]["needs_clarification"] is False
    assert m_cam.json()["data"]["memory_record"]["id"] >= 1


def test_complete_voice_workflows_and_db_restart_persistence(tmp_path):
    from services.task_engine import TaskEngineService

    db_file = str(tmp_path / "restart_e2e.db")
    test_db = BackendDatabase(db_file)
    backend_main.db = test_db
    backend_main.memory_service = VisualMemoryEngineService(db=test_db)
    backend_main.expiry_service = ExpiryEngineService(db=test_db)
    backend_main.change_service = ChangeDetectionService(db=test_db)
    backend_main.task_service = TaskEngineService(db=test_db)
    client = TestClient(backend_main.app)

    # 1. Natural phrasing variations for memory storage, updates, retrieval & deletion
    assert client.post("/api/v1/query", json={"query": "I kept my phone in the bedroom.", "user_id": "w_user"}).json()["intent"] == "MEMORY_STORE"
    r_phone = client.post("/api/v1/query", json={"query": "Can you tell me where my phone is?", "user_id": "w_user"}).json()
    assert r_phone["intent"] == "MEMORY_RETRIEVE"
    assert "bedroom" in r_phone["response"].lower()

    client.post("/api/v1/query", json={"query": "Remember that I kept my glasses on the dining table.", "user_id": "w_user"})
    r_glasses = client.post("/api/v1/query", json={"query": "Do you remember where I placed my glasses?", "user_id": "w_user"}).json()
    assert r_glasses["intent"] == "MEMORY_RETRIEVE"
    assert "dining table" in r_glasses["response"].lower()

    client.post("/api/v1/query", json={"query": "Remember that I kept my wallet on the sofa.", "user_id": "w_user"})
    r_wallet = client.post("/api/v1/query", json={"query": "Can you tell me where my wallet is?", "user_id": "w_user"}).json()
    assert r_wallet["intent"] == "MEMORY_RETRIEVE"
    assert "sofa" in r_wallet["response"].lower()

    # 2. Medical expiry registration with 15 December 2026 + "Track my ... expiry" + "next month" + update without duplicates
    exp_save = client.post("/api/v1/query", json={"query": "My Paracetamol expires on 15 December 2026.", "user_id": "w_user"}).json()
    assert exp_save["intent"] == "EXPIRY_QUERY"
    assert "2026-12-15" in exp_save["response"]
    assert "pending_confirmation" not in exp_save["data"]

    track_res = client.post("/api/v1/query", json={"query": "Track my Aspirin expiry.", "user_id": "w_user"}).json()
    assert track_res["intent"] == "EXPIRY_QUERY"
    assert track_res["data"]["needs_clarification"] is True
    assert track_res["data"]["pending_item"].lower() == "aspirin"

    next_month_res = client.post("/api/v1/query", json={"query": "My medicine expires next month.", "user_id": "w_user"}).json()
    assert next_month_res["intent"] == "EXPIRY_QUERY"
    assert next_month_res["data"]["pending_confirmation"]["expiry_date"] is not None

    # Updating Paracetamol updates the same row (no duplicate row created)
    client.post("/api/v1/query", json={"query": "Update Paracetamol expiry to 20 January 2027.", "user_id": "w_user"})
    all_exp = backend_main.expiry_service.list_expiry_items(user_id="w_user")
    paracetamols = [e for e in all_exp if e["item"].lower() == "paracetamol"]
    assert len(paracetamols) == 1
    assert paracetamols[0]["expiry_date"] == "2027-01-20"

    # Targeted deletion
    del_mem = client.post("/api/v1/query", json={"query": "Forget my wallet", "user_id": "w_user"}).json()
    assert del_mem["intent"] == "MEMORY_STORE"
    assert "removed" in del_mem["response"].lower()
    del_exp = client.post("/api/v1/query", json={"query": "Delete Paracetamol from expiry", "user_id": "w_user"}).json()
    assert del_exp["intent"] == "EXPIRY_QUERY"
    assert "removed" in del_exp["response"].lower()

    # 3. Re-instantiate fresh BackendDatabase + Services (simulating full server restart)
    restarted_db = BackendDatabase(db_file)
    backend_main.db = restarted_db
    backend_main.memory_service = VisualMemoryEngineService(db=restarted_db)
    backend_main.expiry_service = ExpiryEngineService(db=restarted_db)
    client2 = TestClient(backend_main.app)

    after_restart = client2.post("/api/v1/query", json={"query": "Where is my phone?", "user_id": "w_user"}).json()
    assert "bedroom" in after_restart["response"].lower()


