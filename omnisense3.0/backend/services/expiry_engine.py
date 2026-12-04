import calendar
import re
from datetime import date, datetime, timedelta
from typing import Dict, List, Any, Optional
from database import BackendDatabase

MONTH_MAP = {
    "jan": 1, "january": 1,
    "feb": 2, "february": 2,
    "mar": 3, "march": 3,
    "apr": 4, "april": 4,
    "may": 5,
    "jun": 6, "june": 6,
    "jul": 7, "july": 7,
    "aug": 8, "august": 8,
    "sep": 9, "sept": 9, "september": 9,
    "oct": 10, "october": 10,
    "nov": 11, "november": 11,
    "dec": 12, "december": 12,
}

WEEKDAY_MAP = {
    "monday": 0, "mon": 0,
    "tuesday": 1, "tue": 1, "tues": 1,
    "wednesday": 2, "wed": 2,
    "thursday": 3, "thu": 3, "thur": 3, "thurs": 3,
    "friday": 4, "fri": 4,
    "saturday": 5, "sat": 5,
    "sunday": 6, "sun": 6,
}


class ExpiryEngineService:
    """
    Persistent SQLite-backed expiry date parsing, registration, and dynamic status engine.
    Supports four exact status categories:
    - expired
    - expiring_7_days
    - expiring_30_days
    - valid
    """

    GENERIC_ITEM_WORDS = {"medicine", "this medicine", "my medicine", "product", "item", "it", "this", "tablet", "pill"}

    def __init__(self, db: Optional[BackendDatabase] = None):
        self.db = db or BackendDatabase()

    @staticmethod
    def compute_status(expiry_dt: date, ref_date: Optional[date] = None) -> tuple[int, str]:
        ref = ref_date or date.today()
        days_remaining = (expiry_dt - ref).days
        if days_remaining < 0:
            return days_remaining, "expired"
        if days_remaining <= 7:
            return days_remaining, "expiring_7_days"
        if days_remaining <= 30:
            return days_remaining, "expiring_30_days"
        return days_remaining, "valid"

    @staticmethod
    def parse_expiry_date(raw_text: str, today: Optional[date] = None) -> Optional[date]:
        if not raw_text:
            return None
        ref = today or date.today()
        s = raw_text.strip()
        s_lower = s.lower()

        if re.search(r"\btoday\b", s_lower):
            return ref
        if re.search(r"\btomorrow\b", s_lower):
            return ref + timedelta(days=1)
        if re.search(r"\bnext\s+week\b|\bin\s+a\s+week\b", s_lower):
            return ref + timedelta(weeks=1)
        if re.search(r"\bnext\s+month\b|\bin\s+a\s+month\b", s_lower):
            month = ref.month
            year = ref.year + month // 12
            month = month % 12 + 1
            day = min(ref.day, calendar.monthrange(year, month)[1])
            return date(year, month, day)
        if re.search(r"\bend\s+of\s+(?:this\s+)?month\b", s_lower):
            return date(ref.year, ref.month, calendar.monthrange(ref.year, ref.month)[1])
        if re.search(r"\bnext\s+year\b", s_lower):
            year = ref.year + 1
            day = min(ref.day, calendar.monthrange(year, ref.month)[1])
            return date(year, ref.month, day)

        m_in = re.search(r"\bin\s+(\d+)\s+(day|days|week|weeks|month|months)\b", s_lower)
        if m_in:
            qty = int(m_in.group(1))
            unit = m_in.group(2)
            if unit.startswith("day"):
                return ref + timedelta(days=qty)
            if unit.startswith("week"):
                return ref + timedelta(weeks=qty)
            if unit.startswith("month"):
                month = ref.month - 1 + qty
                year = ref.year + month // 12
                month = month % 12 + 1
                day = min(ref.day, calendar.monthrange(year, month)[1])
                return date(year, month, day)

        m_wd = re.search(
            r"\b(?:(next|this|on)\s+)?(monday|tuesday|wednesday|thursday|friday|saturday|sunday)\b",
            s_lower,
        )
        if m_wd:
            target_wd = WEEKDAY_MAP[m_wd.group(2)]
            days_ahead = (target_wd - ref.weekday()) % 7
            if days_ahead == 0:
                days_ahead = 7
            return ref + timedelta(days=days_ahead)

        # YYYY-MM-DD, YYYY/MM/DD, YYYY.MM.DD
        m = re.search(r"\b(20\d{2})[-/.](0?[1-9]|1[0-2])[-/.](0?[1-9]|[12]\d|3[01])\b", s)
        if m:
            try:
                return date(int(m.group(1)), int(m.group(2)), int(m.group(3)))
            except ValueError:
                return None

        # DD-MMM-YYYY or DD MMM YY (e.g. 15-DEC-2026)
        m = re.search(r"\b(0?[1-9]|[12]\d|3[01])[-\s]+([A-Za-z]{3,9})[-\s]+(20\d{2}|2[0-9]|3[0-9]|4[0-5])\b", s)
        if m and m.group(2).lower() in MONTH_MAP:
            month = MONTH_MAP[m.group(2).lower()]
            y_raw = int(m.group(3))
            year = y_raw if y_raw >= 2000 else 2000 + y_raw
            try:
                return date(year, month, int(m.group(1)))
            except ValueError:
                return None

        # DD/MM/YYYY, DD-MM-YYYY, DD.MM.YYYY or MM/DD/YYYY
        m = re.search(r"\b(0?[1-9]|[12]\d|3[01])[-/.](0?[1-9]|[12]\d|3[01])[-/.](20\d{2})\b", s)
        if m:
            a, b, y = int(m.group(1)), int(m.group(2)), int(m.group(3))
            day, month = (a, b) if b <= 12 else (b, a)
            if a <= 12 and b > 12:
                month, day = a, b
            try:
                return date(y, month, day)
            except ValueError:
                return None

        # MonthName DD[, YYYY] e.g. "December 5th", "January 20 2027"
        m = re.search(
            r"\b([A-Za-z]{3,9})\s+(0?[1-9]|[12]\d|3[01])(?:st|nd|rd|th)?(?:\s*,?\s*(20\d{2}))?\b",
            s,
        )
        if m:
            mon_key = m.group(1).lower()
            if mon_key in MONTH_MAP:
                month = MONTH_MAP[mon_key]
                day = int(m.group(2))
                year = int(m.group(3)) if m.group(3) else ref.year
                if not m.group(3):
                    try:
                        if date(year, month, day) < ref:
                            year += 1
                    except ValueError:
                        pass
                try:
                    return date(year, month, day)
                except ValueError:
                    pass

        # DD [of] MonthName[, YYYY] e.g. "15 December 2026", "20 January 2027", "5th of December"
        m = re.search(
            r"\b(0?[1-9]|[12]\d|3[01])(?:st|nd|rd|th)?\s+(?:of\s+)?([A-Za-z]{3,9})(?:\s*,?\s*(20\d{2}))?\b",
            s,
        )
        if m:
            mon_key = m.group(2).lower()
            if mon_key in MONTH_MAP:
                month = MONTH_MAP[mon_key]
                day = int(m.group(1))
                year = int(m.group(3)) if m.group(3) else ref.year
                if not m.group(3):
                    try:
                        if date(year, month, day) < ref:
                            year += 1
                    except ValueError:
                        pass
                try:
                    return date(year, month, day)
                except ValueError:
                    pass

        # YYYY-MM / YYYY/MM -> last day of that month
        m = re.search(r"\b(20\d{2})[-/.](0?[1-9]|1[0-2])\b", s)
        if m:
            year, month = int(m.group(1)), int(m.group(2))
            last_day = calendar.monthrange(year, month)[1]
            return date(year, month, last_day)

        # MM/YYYY or MM.YYYY -> last day of that month
        m = re.search(r"\b(0?[1-9]|1[0-2])[-/.](20\d{2})\b", s)
        if m:
            month, year = int(m.group(1)), int(m.group(2))
            last_day = calendar.monthrange(year, month)[1]
            return date(year, month, last_day)

        # MM/YY or MM.YY -> last day of that month in 20YY (20..45)
        m = re.search(r"\b(0?[1-9]|1[0-2])[-/.](2[0-9]|3[0-9]|4[0-5])\b", s)
        if m:
            month, year = int(m.group(1)), 2000 + int(m.group(2))
            last_day = calendar.monthrange(year, month)[1]
            return date(year, month, last_day)

        # Month name + YYYY / YY (e.g. "Dec 2026", "December 2027")
        m = re.search(r"\b([A-Za-z]{3,9})\s+(20\d{2}|2[0-9]|3[0-9]|4[0-5])\b", s)
        if m:
            mon_key = m.group(1).lower()
            if mon_key in MONTH_MAP:
                month = MONTH_MAP[mon_key]
                year_val = int(m.group(2))
                year = year_val if year_val >= 2000 else 2000 + year_val
                last_day = calendar.monthrange(year, month)[1]
                return date(year, month, last_day)

        return None

    @classmethod
    def extract_expiry_statement(
        cls,
        query: str,
        detected_medicine_name: Optional[str] = None,
        today: Optional[date] = None,
    ) -> Optional[Dict[str, Any]]:
        """
        Detects verbal expiry registration/update statements such as:
        - 'The milk expires on December 5th'
        - 'This medicine expires on 15 December 2026'
        - 'My paracetamol expires on 20 January 2027'
        - 'Track the expiry date of this medicine'
        - 'Remember this medicine'
        """
        q = query.strip()
        q_lower = q.lower()
        is_question = q_lower.startswith(("when ", "what ", "which ", "are ", "is ", "check ", "do ", "tell me "))
        if is_question:
            return None

        # Registration intent without explicit date:
        # "Remember this medicine", "Track the expiry date of this medicine", "Track my Paracetamol expiry"
        m_track = re.search(
            r"(?:remember|track|register|save)\s+(?:the\s+(?:expiry(?:\s+date)?\s+)?(?:of|for)\s+)?(?:my\s+|the\s+|this\s+)?([a-z0-9\s]+?)(?:\s+expiry(?:\s+date)?|\s+expiration)?$",
            q,
            re.IGNORECASE,
        )
        if m_track and not any(k in q_lower for k in ["expires", "expire ", "expiring", "best before", "use by", " on ", " to "]):
            raw_cand = m_track.group(1).strip()
            cleaned = re.sub(r"^(?:this|my|the)\s+", "", raw_cand, flags=re.IGNORECASE).strip()
            is_med_context = any(k in q_lower for k in ["medicine", "expiry", "expire", "paracetamol", "ibuprofen", "aspirin", "amoxicillin", "insulin", "pill", "tablet", "capsule"])
            if is_med_context and cleaned:
                name_cand = detected_medicine_name or "medicine" if cleaned.lower() in cls.GENERIC_ITEM_WORDS else cleaned
                return {
                    "item": name_cand,
                    "category": "medicine",
                    "expiry_date": None,
                    "raw_expiry_text": "",
                    "needs_clarification": True,
                    "is_generic_name": name_cand.lower() in cls.GENERIC_ITEM_WORDS,
                }

        if not any(k in q_lower for k in ["expire", "expires", "expiring", "expiry", "best before", "use by"]):
            return None

        m = re.search(
            r"^(?:save|record|remember|log|add|set|update|correct|register|track|the|my|this)?\s*(.+?)\s+(?:expires?|expiring|expiry(?:\s+date)?(?:\s+is)?|best\s+before|use\s+by)\s*(?:on|at|is|to|as|for)?\s*(.+)$",
            q,
            re.IGNORECASE,
        )
        if not m:
            return None

        raw_item = re.sub(r"^(?:(?:that|the|my|this|a|an)\s+)+", "", m.group(1).strip(), flags=re.IGNORECASE).strip()
        raw_date_part = m.group(2).strip().rstrip(".!?")

        is_generic = not raw_item or raw_item.lower() in cls.GENERIC_ITEM_WORDS
        if is_generic and detected_medicine_name and detected_medicine_name.lower() not in {"scanned product", "medicine", "unknown medicine"}:
            raw_item = detected_medicine_name
            is_generic = False
        elif not raw_item:
            raw_item = "medicine"

        parsed = cls.parse_expiry_date(raw_date_part, today=today)
        category = (
            "medicine"
            if any(k in q_lower for k in ["medicine", "paracetamol", "ibuprofen", "pill", "tablet", "syrup", "drops", "capsule"])
            else "food_label"
        )

        if parsed is None:
            return {
                "item": raw_item,
                "category": category,
                "expiry_date": None,
                "raw_expiry_text": raw_date_part,
                "needs_clarification": True,
                "is_generic_name": is_generic,
            }

        return {
            "item": raw_item,
            "category": category,
            "expiry_date": parsed.isoformat(),
            "raw_expiry_text": raw_date_part,
            "needs_clarification": False,
            "is_generic_name": is_generic,
        }

    def store_expiry(
        self,
        item: str,
        category: str,
        expiry_date: str,
        source: str = "manual",
        user_id: str = "default_user",
        confidence: float = 0.90,
        today: Optional[date] = None,
    ) -> Dict[str, Any]:
        parsed = self.parse_expiry_date(expiry_date, today=today)
        if parsed is None:
            raise ValueError(f"Invalid or unclear expiry date: '{expiry_date}'")

        normalized_date = parsed.isoformat()
        ts = datetime.now().isoformat()

        existing = self.db.fetch_one(
            "SELECT id FROM expiry_items WHERE user_id = ? AND lower(item) = lower(?)",
            (user_id, item.strip()),
        )
        if existing:
            row_id = existing["id"]
            self.db.execute(
                """
                UPDATE expiry_items
                SET category = ?, expiry_date = ?, raw_expiry_text = ?, confidence = ?, source = ?, timestamp = ?
                WHERE id = ?
                """,
                (category, normalized_date, expiry_date.strip(), float(confidence), source, ts, row_id),
            )
        else:
            row_id = self.db.execute(
                """
                INSERT INTO expiry_items
                (user_id, item, category, expiry_date, raw_expiry_text, confidence, source, timestamp)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (user_id, item.strip(), category, normalized_date, expiry_date.strip(), float(confidence), source, ts),
            )

        days_remaining, status = self.compute_status(parsed, ref_date=today)
        record = {
            "id": row_id,
            "user_id": user_id,
            "item": item.strip(),
            "category": category,
            "expiry_date": normalized_date,
            "raw_expiry_text": expiry_date.strip(),
            "confidence": float(confidence),
            "source": source,
            "timestamp": ts,
            "days_remaining": days_remaining,
            "status": status,
        }
        print(f"[BACKEND EXPIRY] Persisted expiry #{row_id}: {item} -> {normalized_date} ({status})")
        return record

    def list_expiry_items(self, user_id: str = "default_user", today: Optional[date] = None) -> List[Dict[str, Any]]:
        ref_date = today or date.today()
        rows = self.db.fetch_all(
            "SELECT * FROM expiry_items WHERE user_id = ? ORDER BY expiry_date ASC",
            (user_id,),
        )
        enriched = []
        for r in rows:
            parsed = self.parse_expiry_date(r["expiry_date"], today=ref_date)
            if parsed is None:
                continue
            days_remaining, status = self.compute_status(parsed, ref_date=ref_date)
            enriched.append({**r, "days_remaining": days_remaining, "status": status})
        return enriched

    def get_expiring_soon(self, days: int = 30, user_id: str = "default_user", today: Optional[date] = None) -> List[Dict[str, Any]]:
        items = self.list_expiry_items(user_id=user_id, today=today)
        return [i for i in items if i["days_remaining"] is not None and i["days_remaining"] <= days]

    def _format_item_status(self, r: Dict[str, Any]) -> str:
        days = r.get("days_remaining")
        status = r.get("status", "valid")
        if days is None:
            return f"{r['item']} expires on {r['expiry_date']}"
        if status == "expired":
            return f"Warning: {r['item']} is expired ({-days} day(s) ago on {r['expiry_date']})"
        if days == 0:
            return f"Warning: {r['item']} expires today ({r['expiry_date']})"
        if status == "expiring_7_days":
            return f"Alert: {r['item']} expires within 7 days ({days} day(s) left, on {r['expiry_date']})"
        if status == "expiring_30_days":
            return f"Notice: {r['item']} expires within 30 days ({days} day(s) left, on {r['expiry_date']})"
        return f"{r['item']} is valid and expires on {r['expiry_date']} ({days} days remaining)"

    def check_expiry(self, query: str, user_id: str = "default_user", today: Optional[date] = None) -> str:
        q = query.lower().strip()
        items = self.list_expiry_items(user_id=user_id, today=today)
        if not items:
            return "You do not have any registered items or medicines with expiry dates yet."

        # Check specific item first (e.g. "What is the expiry date of paracetamol?")
        q_tokens = {
            t for t in re.findall(r"[a-z0-9]+", q)
            if len(t) > 2 and t not in {
                "the", "this", "that", "when", "does", "what", "which", "expire", "expires",
                "expired", "expiring", "expiry", "date", "dates", "are", "any", "items", "item",
                "medicine", "medicines", "registered", "saved", "stored", "tell", "soon",
                "within", "days", "check", "show", "list", "find", "please", "give", "have",
                "has", "about", "with", "for", "from", "some", "mine", "your", "detail",
                "details", "status", "week", "month",
            }
        }
        matching = []
        for r in items:
            item_lower = r["item"].lower()
            item_tokens = set(re.findall(r"[a-z0-9]+", item_lower))
            if item_lower in q or (q_tokens and (q_tokens & item_tokens)):
                matching.append(self._format_item_status(r))

        if matching:
            return f"Expiry details: {', '.join(matching)}."

        # If user asked specifically about a named item that was NOT registered (e.g. "When does Ibuprofen expire?")
        if q_tokens and not any(k in q for k in ["soon", "all", "anything", "registered", "pantry", "stored", "database"]):
            return f"No expiry record was found for '{' '.join(sorted(q_tokens))}'."

        # Expired query ("Is any of my medicine expired?")
        if "expired" in q and "soon" not in q:
            expired = [self._format_item_status(r) for r in items if r["status"] == "expired"]
            if expired:
                return f"Expired items: {', '.join(expired)}."
            return "None of your registered medicines or items are currently expired."

        # Expiring soon ("Which medicines are expiring soon?", "expiring within 7 days", "this month")
        if any(k in q for k in ["soon", "this week", "7 day", "this month", "30 day"]):
            threshold = 7 if ("week" in q or "7 day" in q) else 30
            soon = [self._format_item_status(r) for r in items if r["days_remaining"] is not None and r["days_remaining"] <= threshold]
            if soon:
                return f"Items expiring within {threshold} days or already expired: {', '.join(soon)}."
            return f"No registered items are expiring within the next {threshold} days."

        # Generic medicine/all query ("When does my medicine expire?", "Tell me the expiry date of the medicine I registered.")
        if "medicine" in q:
            meds = [r for r in items if r.get("category") == "medicine"] or items
            return f"Registered expiry details: {', '.join(self._format_item_status(r) for r in meds)}."

        return f"Registered expiry details: {', '.join(self._format_item_status(r) for r in items)}."

    def delete_expiry_item(self, item_query: str, user_id: str = "default_user") -> Dict[str, Any]:
        target = item_query.lower().strip()
        rows = self.db.fetch_all("SELECT id, item FROM expiry_items WHERE user_id = ?", (user_id,))
        for r in rows:
            if r["item"].lower() == target or target in r["item"].lower():
                self.db.execute("DELETE FROM expiry_items WHERE id = ?", (r["id"],))
                return {
                    "deleted": True,
                    "item": r["item"],
                    "response": f"Removed {r['item']} from expiry tracking.",
                }
        return {
            "deleted": False,
            "item": item_query,
            "response": f"No registered expiry record found for {item_query}.",
        }

    def clear_expiry_items(self, user_id: str = "default_user") -> int:
        existing = self.db.fetch_all("SELECT id FROM expiry_items WHERE user_id = ?", (user_id,))
        self.db.execute("DELETE FROM expiry_items WHERE user_id = ?", (user_id,))
        return len(existing)
