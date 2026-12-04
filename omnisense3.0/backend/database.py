"""
Persistent SQLite storage layer for OmniSense backend services:
- Visual memory records, descriptions, embeddings & location history
- Expiry tracking records
- Scene baselines for temporal change detection
- Multi-step task sessions
"""

import os
import sqlite3
import threading
from typing import Optional


class BackendDatabase:
    def __init__(self, db_path: Optional[str] = None):
        if db_path is None:
            base_dir = os.path.dirname(os.path.abspath(__file__))
            db_path = os.path.join(base_dir, "omnisense_backend.db")
        self.db_path = db_path
        self._lock = threading.RLock()
        self._init_schema()

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(self.db_path, check_same_thread=False)
        conn.row_factory = sqlite3.Row
        return conn

    def _init_schema(self) -> None:
        with self._lock:
            conn = self._connect()
            try:
                cur = conn.cursor()
                cur.execute(
                    """
                    CREATE TABLE IF NOT EXISTS visual_memory (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        user_id TEXT NOT NULL DEFAULT 'default_user',
                        object_name TEXT NOT NULL,
                        user_defined_name TEXT NOT NULL,
                        location_context TEXT NOT NULL,
                        description TEXT NOT NULL DEFAULT '',
                        confidence REAL NOT NULL DEFAULT 0.90,
                        request_id TEXT,
                        embedding TEXT NOT NULL DEFAULT '[]',
                        history_json TEXT NOT NULL DEFAULT '[]',
                        timestamp TEXT NOT NULL
                    )
                    """
                )
                # Safe column migration for existing DBs
                existing_cols = {
                    row["name"] for row in cur.execute("PRAGMA table_info(visual_memory)").fetchall()
                }
                if "description" not in existing_cols:
                    cur.execute("ALTER TABLE visual_memory ADD COLUMN description TEXT NOT NULL DEFAULT ''")
                if "history_json" not in existing_cols:
                    cur.execute("ALTER TABLE visual_memory ADD COLUMN history_json TEXT NOT NULL DEFAULT '[]'")

                cur.execute(
                    """
                    CREATE TABLE IF NOT EXISTS expiry_items (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        user_id TEXT NOT NULL DEFAULT 'default_user',
                        item TEXT NOT NULL,
                        category TEXT NOT NULL DEFAULT 'general',
                        expiry_date TEXT NOT NULL,
                        raw_expiry_text TEXT,
                        confidence REAL NOT NULL DEFAULT 0.90,
                        source TEXT NOT NULL DEFAULT 'manual',
                        timestamp TEXT NOT NULL
                    )
                    """
                )
                cur.execute(
                    """
                    CREATE TABLE IF NOT EXISTS scene_baselines (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        user_id TEXT NOT NULL DEFAULT 'default_user',
                        scene_name TEXT NOT NULL DEFAULT 'default',
                        objects_json TEXT NOT NULL,
                        grid_signature_json TEXT NOT NULL,
                        image_hash TEXT,
                        timestamp TEXT NOT NULL,
                        UNIQUE(user_id, scene_name)
                    )
                    """
                )
                cur.execute(
                    """
                    CREATE TABLE IF NOT EXISTS task_sessions (
                        session_id TEXT PRIMARY KEY,
                        user_id TEXT NOT NULL,
                        task_type TEXT NOT NULL,
                        target_item TEXT,
                        state TEXT NOT NULL,
                        step_index INTEGER NOT NULL DEFAULT 0,
                        context_json TEXT NOT NULL DEFAULT '{}',
                        updated_at TEXT NOT NULL
                    )
                    """
                )
                conn.commit()
            finally:
                conn.close()

    def execute(self, query: str, params: tuple = ()) -> int:
        with self._lock:
            conn = self._connect()
            try:
                cur = conn.cursor()
                cur.execute(query, params)
                conn.commit()
                return cur.lastrowid
            finally:
                conn.close()

    def fetch_all(self, query: str, params: tuple = ()) -> list[dict]:
        with self._lock:
            conn = self._connect()
            try:
                cur = conn.cursor()
                cur.execute(query, params)
                rows = cur.fetchall()
                return [dict(r) for r in rows]
            finally:
                conn.close()

    def fetch_one(self, query: str, params: tuple = ()) -> Optional[dict]:
        with self._lock:
            conn = self._connect()
            try:
                cur = conn.cursor()
                cur.execute(query, params)
                row = cur.fetchone()
                return dict(row) if row is not None else None
            finally:
                conn.close()
