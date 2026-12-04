import base64
import io
import re
from typing import List, Dict, Any, Optional
from PIL import Image, ImageEnhance, ImageOps
import numpy as np
from services.expiry_engine import ExpiryEngineService


EXPIRY_REGEX = re.compile(
    r"(?:exp(?:iry|ires)?(?:\s*date|\s*end)?|best\s*before|use\s*(?:by|before)|valid\s*thru|bb)[:.\s]*"
    r"([0-9]{4}[-/.][0-9]{1,2}[-/.][0-9]{1,2}"
    r"|[0-9]{1,2}[-/.][0-9]{1,2}[-/.][0-9]{2,4}"
    r"|[0-9]{1,2}[-\s]+[A-Za-z]{3,9}[-\s]+(?:20)?[0-9]{2}"
    r"|[0-9]{1,2}[-/.][0-9]{2,4}"
    r"|[0-9]{4}[-/.][0-9]{1,2}"
    r"|[A-Za-z]{3,9}\s+[0-9]{1,2}(?:st|nd|rd|th)?(?:\s*,?\s*20[0-9]{2})?"
    r"|[A-Za-z]{3,9}\s+20[0-9]{2})",
    re.IGNORECASE,
)

BOILERPLATE_LINE_RE = re.compile(
    r"^(?:exp|expiry|best\s*before|use\s*(?:by|before)|bb|date|rx\s*#|mfg|lot|batch|"
    r"nutrition\s*facts|ingredients\b|keep\s+out\s+of\s+reach|directions|warnings?|"
    r"thank\s+you|welcome|tax\s*invoice|cash\s*receipt|tel:|phone:|gst)",
    re.IGNORECASE,
)


class OCREngine:
    _reader = None

    @classmethod
    def get_reader(cls):
        if cls._reader is None:
            import easyocr
            cls._reader = easyocr.Reader(["en"], gpu=False, verbose=False)
        return cls._reader

    @staticmethod
    def preprocess_image(img: Image.Image) -> Image.Image:
        """Upscale small images and boost contrast/sharpness slightly for better OCR."""
        w, h = img.size
        min_dim = min(w, h)
        if 0 < min_dim < 480:
            scale = 480.0 / min_dim
            img = img.resize((int(round(w * scale)), int(round(h * scale))), Image.Resampling.BICUBIC)
        img = ImageEnhance.Contrast(img).enhance(1.25)
        img = ImageEnhance.Sharpness(img).enhance(1.2)
        return img

    @classmethod
    def extract_lines(cls, image_b64: Optional[str]) -> List[str]:
        """Extracts raw textual content lines from base64 image frame using EasyOCR."""
        if not image_b64 or not image_b64.strip():
            return []
        try:
            clean_b64 = image_b64.split(",", 1)[1] if "," in image_b64 else image_b64
            image_bytes = base64.b64decode(clean_b64)
            raw_img = Image.open(io.BytesIO(image_bytes)).convert("RGB")
            img = cls.preprocess_image(ImageOps.exif_transpose(raw_img))
            img_np = np.array(img)

            reader = cls.get_reader()
            results = reader.readtext(img_np)
            lines = [t[1].strip() for t in results if t[1] and t[1].strip()]
            print(f"[OCR ENGINE] Extracted {len(lines)} text lines using EasyOCR.")
            return lines
        except Exception as e:
            print(f"[OCR ENGINE ERROR] Dynamic text extraction failed: {e}")
            return []

    @staticmethod
    def _pick_meaningful_title(lines: List[str], category: str = "general_document") -> str:
        """Selects the first meaningful product/document title line, skipping OCR noise and boilerplate."""
        if category == "medicine":
            for line in lines:
                cleaned = line.strip()
                if BOILERPLATE_LINE_RE.match(cleaned):
                    continue
                if re.search(r"\b\d+\s*(?:mg|ml|mcg|g)\b", cleaned, re.IGNORECASE) and re.search(r"[A-Za-z]{3,}", cleaned):
                    return cleaned
        for line in lines:
            cleaned = line.strip()
            alpha_count = sum(1 for ch in cleaned if ch.isalpha())
            if alpha_count >= 3 and not BOILERPLATE_LINE_RE.match(cleaned):
                return cleaned
        for line in lines:
            cleaned = line.strip()
            if sum(1 for ch in cleaned if ch.isalpha()) >= 3:
                return cleaned
        return "Scanned Product"

    @classmethod
    def _extract_validated_expiry(cls, full_text: str) -> Optional[str]:
        """Extracts an expiry date string only if parses as a real calendar date."""
        for match in EXPIRY_REGEX.finditer(full_text):
            candidate = match.group(1).strip()
            parsed = ExpiryEngineService.parse_expiry_date(candidate)
            if parsed is not None:
                return parsed.isoformat()
        return None

    @staticmethod
    def _detect_category(full_text: str) -> str:
        text_lower = full_text.lower()
        med_score = 0
        for kw in [
            "paracetamol", "ibuprofen", "aspirin", "amoxicillin", "insulin",
            "tablet", "capsule", "dosage", "prescription", "pharma", "syrup", "drops", "ointment",
        ]:
            if kw in text_lower:
                med_score += 2
        if re.search(r"\b\d+\s*(?:mg|ml|mcg)\b", text_lower):
            med_score += 2
        if re.search(r"\brx\s*#?", text_lower):
            med_score += 2
        if re.search(r"\b(?:exp|expiry|expiration)\b", text_lower):
            med_score += 1

        bill_score = 0
        for kw in [
            "receipt", "invoice", "subtotal", "grand total", "amount due", "balance due",
            "vendor", "paid via", "visa", "mastercard", "tax", "gst", "change", "cashier",
        ]:
            if kw in text_lower:
                bill_score += 2
        if re.search(r"\btotal(?:\s+amount)?\b", text_lower):
            bill_score += 2
        if re.search(r"[\$₹€£]\s*[0-9]+(?:\.[0-9]{2})?", text_lower):
            bill_score += 1

        food_score = 0
        for kw in [
            "ingredients", "calories", "nutrition", "allergens", "net wt", "serving size",
            "best before", "use by", "gluten", "carbohydrate", "protein", "sodium", "cereal", "yogurt",
        ]:
            if kw in text_lower:
                food_score += 2

        if bill_score >= med_score and bill_score >= food_score and bill_score >= 2:
            return "bill_receipt"
        if food_score > med_score and food_score >= 2:
            return "food_label"
        if med_score >= 2:
            return "medicine"
        return "general_document"

    @classmethod
    def parse_text_lines(cls, lines: List[str], query: str = "") -> Dict[str, Any]:
        """
        Parses extracted OCR text lines to categorize documents
        (medicine, bill/receipt, food label, general document) and extract validated fields.
        """
        if not lines:
            return {
                "category": "none",
                "title": "No Text Detected",
                "fields": {},
                "extracted_expiry_date": None,
                "detected_item_name": None,
                "summary": "No readable text was detected in the current image.",
            }

        full_text = " ".join(lines)
        text_lower = full_text.lower()
        clean_summary = " ".join(lines[:4])
        extracted_expiry = cls._extract_validated_expiry(full_text)
        category = cls._detect_category(full_text)
        title_line = cls._pick_meaningful_title(lines, category=category)

        # 1. Medicine Packaging / Prescription Parser
        if category == "medicine":
            fields = {"Extracted Text": clean_summary, "Medicine Name": title_line}

            dosage_match = re.search(r"(\d+\s*(?:mg|ml|mcg|g))\b", text_lower)
            if dosage_match:
                fields["Dosage"] = dosage_match.group(1)

            dir_line = next(
                (l for l in lines if re.search(r"\b(?:take|apply|use|every|daily|twice|once)\b", l, re.IGNORECASE)),
                None,
            )
            if dir_line:
                fields["Directions"] = dir_line

            if extracted_expiry:
                fields["Expiry Date"] = extracted_expiry

            extra = []
            if "Dosage" in fields:
                extra.append(f"Dosage {fields['Dosage']}")
            if "Directions" in fields:
                extra.append(fields["Directions"])
            if extracted_expiry:
                extra.append(f"Expiry date: {extracted_expiry}")
            summary = f"Detected medicine packaging ({title_line}). " + (". ".join(extra) + "." if extra else f"Details: {clean_summary}.")
            return {
                "category": "medicine",
                "title": f"Medicine Packaging: {title_line}",
                "fields": fields,
                "extracted_expiry_date": extracted_expiry,
                "detected_item_name": title_line,
                "summary": summary,
            }

        # 2. Bill / Receipt Parser
        if category == "bill_receipt":
            fields = {"Vendor / Line": title_line}

            total_match = re.search(
                r"(?:grand\s+total|total\s+amount|amount\s+due|balance\s+due|total)[:\s]*([\$₹€£]|Rs\.?)?\s*([0-9][0-9,]*\.[0-9]{2})",
                full_text,
                re.IGNORECASE,
            )
            if total_match:
                sym = total_match.group(1) or "$"
                fields["Total Amount"] = f"{sym}{total_match.group(2)}"

            tax_match = re.search(r"(?:tax|gst|vat)(?:\s+amount)?[:\s]*([\$₹€£]|Rs\.?)?\s*([0-9][0-9,]*\.[0-9]{2})", full_text, re.IGNORECASE)
            if tax_match:
                sym = tax_match.group(1) or "$"
                fields["Tax"] = f"{sym}{tax_match.group(2)}"

            total_part = f" Total amount: {fields['Total Amount']}." if "Total Amount" in fields else ""
            tax_part = f" Tax: {fields['Tax']}." if "Tax" in fields else ""
            summary = f"Receipt detected: {title_line}.{total_part}{tax_part} Content: {clean_summary}."
            return {
                "category": "bill_receipt",
                "title": f"Store Receipt: {title_line}",
                "fields": fields,
                "extracted_expiry_date": None,
                "detected_item_name": title_line,
                "summary": summary,
            }

        # 3. Food Product Nutrition Parser
        if category == "food_label":
            fields = {"Product Info": title_line}
            if extracted_expiry:
                fields["Expiry Date"] = extracted_expiry
            cal_match = re.search(r"calories[:\s]*(\d+)", text_lower)
            if cal_match:
                fields["Calories"] = cal_match.group(1)
            allergens = [
                a for a in ["peanut", "tree nut", "nuts", "milk", "dairy", "soy", "gluten", "wheat", "egg", "shellfish", "sesame"]
                if a in text_lower
            ]
            if allergens:
                fields["Allergen Warning"] = ", ".join(allergens)

            parts = [f"Food label detected ({title_line})."]
            if "Calories" in fields:
                parts.append(f"Calories: {fields['Calories']}.")
            if allergens:
                parts.append(f"Allergen warning: {', '.join(allergens)}.")
            if extracted_expiry:
                parts.append(f"Best before / Expiry: {extracted_expiry}.")
            parts.append(clean_summary)
            return {
                "category": "food_label",
                "title": f"Food Packaging Label: {title_line}",
                "fields": fields,
                "extracted_expiry_date": extracted_expiry,
                "detected_item_name": title_line,
                "summary": " ".join(parts),
            }

        # 4. General Document Reader
        fields = {"Text Content": clean_summary}
        if extracted_expiry:
            fields["Date"] = extracted_expiry
        return {
            "category": "general_document",
            "title": "Printed Document Text",
            "fields": fields,
            "extracted_expiry_date": extracted_expiry,
            "detected_item_name": title_line,
            "summary": f"Text read from image: {clean_summary}.",
        }

    @classmethod
    def process_text(cls, raw_text: str, query: str = "") -> Dict[str, Any]:
        """Parses raw OCR or user-supplied text lines."""
        lines = [line.strip() for line in re.split(r"[\r\n]+", raw_text or "") if line.strip()]
        return cls.parse_text_lines(lines, query)

    @classmethod
    def process_image_or_query(cls, image_b64: Optional[str], query: str) -> Dict[str, Any]:
        """Entry point for OCR processing on an image frame (with text fallback)."""
        if image_b64 and image_b64.strip():
            lines = cls.extract_lines(image_b64)
            return cls.parse_text_lines(lines, query)
        return cls.process_text(query, query)
