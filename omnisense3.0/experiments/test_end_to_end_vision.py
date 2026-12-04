import os
import sys
import base64
import io
import asyncio
from PIL import Image, ImageDraw, ImageFont

# Add backend directory to sys.path
backend_dir = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "backend")
if backend_dir not in sys.path:
    sys.path.insert(0, backend_dir)

from schemas import QueryRequest
from main import process_multimodal_query

def create_test_images():
    images = {}
    
    # Image 1: Bus & People image (existing bus.jpg)
    bus_path = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "bus.jpg")
    if os.path.exists(bus_path):
        with open(bus_path, "rb") as f:
            images["Image 1 (Bus & People)"] = ("bus.jpg", f.read(), "What is in front of me?")
    else:
        # Fallback image 1
        img1 = Image.new("RGB", (640, 480), color=(200, 220, 255))
        d1 = ImageDraw.Draw(img1)
        d1.rectangle([200, 100, 440, 400], fill=(50, 100, 200))
        buf1 = io.BytesIO()
        img1.save(buf1, format="JPEG")
        images["Image 1 (Blue Bottle Frame)"] = ("bottle_frame.jpg", buf1.getvalue(), "What is in front of me?")

    # Image 2: Laptop representation
    img2 = Image.new("RGB", (640, 480), color=(240, 240, 240))
    d2 = ImageDraw.Draw(img2)
    d2.rectangle([100, 100, 540, 350], fill=(80, 80, 80), outline=(0, 0, 0)) # Screen
    d2.rectangle([50, 350, 590, 420], fill=(160, 160, 160), outline=(0, 0, 0)) # Base
    buf2 = io.BytesIO()
    img2.save(buf2, format="JPEG")
    images["Image 2 (Laptop Layout)"] = ("laptop_synth.jpg", buf2.getvalue(), "Do you see a laptop?")

    # Image 3: Chair & Table representation
    img3 = Image.new("RGB", (640, 480), color=(255, 255, 255))
    d3 = ImageDraw.Draw(img3)
    d3.rectangle([50, 250, 400, 450], fill=(139, 69, 19)) # Table
    d3.rectangle([450, 180, 580, 450], fill=(100, 50, 0)) # Chair
    buf3 = io.BytesIO()
    img3.save(buf3, format="JPEG")
    images["Image 3 (Furniture Scene)"] = ("chair_table_synth.jpg", buf3.getvalue(), "Describe the room scene")

    # Image 4: Medicine Package (OCR)
    img4 = Image.new("RGB", (500, 300), color=(255, 255, 255))
    d4 = ImageDraw.Draw(img4)
    d4.rectangle([10, 10, 490, 290], outline=(0, 120, 200), width=3)
    d4.text((30, 30), "AMOXICILLIN 500mg Capsules", fill=(0, 0, 0))
    d4.text((30, 70), "Take 1 capsule every 8 hours", fill=(0, 0, 0))
    d4.text((30, 110), "Rx #994821 - Pharma Care", fill=(0, 0, 0))
    d4.text((30, 150), "Exp Date: 08/2028", fill=(200, 0, 0))
    buf4 = io.BytesIO()
    img4.save(buf4, format="PNG")
    images["Image 4 (Medicine Packaging)"] = ("medicine_pkg.png", buf4.getvalue(), "Read medicine label")

    # Image 5: Store Bill / Receipt (OCR)
    img5 = Image.new("RGB", (450, 400), color=(250, 250, 250))
    d5 = ImageDraw.Draw(img5)
    d5.text((30, 20), "CORNER COFFEE SHOP", fill=(0, 0, 0))
    d5.text((30, 60), "1x Large Latte    $5.50", fill=(0, 0, 0))
    d5.text((30, 100), "1x Croissant       $4.00", fill=(0, 0, 0))
    d5.text((30, 150), "Subtotal:          $9.50", fill=(0, 0, 0))
    d5.text((30, 180), "Tax Amount:        $0.95", fill=(0, 0, 0))
    d5.text((30, 220), "Total Amount:      $10.45", fill=(0, 0, 0))
    d5.text((30, 270), "Paid via Visa ending 4921", fill=(0, 0, 0))
    buf5 = io.BytesIO()
    img5.save(buf5, format="PNG")
    images["Image 5 (Store Receipt)"] = ("receipt_bill.png", buf5.getvalue(), "Read this receipt total")

    return images

async def run_tests():
    print("=========================================================================")
    print("         OMNISENSE MULTIMODAL DYNAMIC VISION PIPELINE TEST SUITE          ")
    print("=========================================================================\n")

    test_images = create_test_images()
    results_history = []

    for name, (filename, bytes_data, query) in test_images.items():
        b64 = base64.b64encode(bytes_data).decode("utf-8")
        req = QueryRequest(query=query, image_b64=b64, user_id="test_user")

        print(f"-------------------------------------------------------------------------")
        print(f"TEST CASE: {name}")
        print(f"User Query: '{query}'")

        response = await process_multimodal_query(req)
        
        data = response.data
        req_id = data.get("request_id")
        img_info = data.get("image_info") or {}
        raw = data.get("raw_model_response") or {}
        parsed = data.get("parsed_detection") or {}
        
        print(f"\n--- LOGGED VERIFICATION RECORD ---")
        print(f"  • Request ID           : {req_id}")
        print(f"  • Image Filename       : {filename}")
        print(f"  • Image Hash           : {img_info.get('hash')}")
        print(f"  • Image Dimensions     : {img_info.get('width')}x{img_info.get('height')}")
        print(f"  • Image Size           : {img_info.get('size_bytes')} bytes")
        print(f"  • Timestamp            : {img_info.get('timestamp')}")
        print(f"  • Model Used           : {data.get('model_used')}")
        print(f"  • Model Request Status : {data.get('model_request_status')}")
        print(f"  • Raw Model Detections : {raw.get('detections')}")
        print(f"  • Raw OCR Text Lines   : {raw.get('text_lines')}")
        print(f"  • Parsed Scene         : {parsed.get('scene')}")
        print(f"  • Final Assistant Text : \"{response.response}\"")
        print(f"-------------------------------------------------------------------------\n")

        results_history.append((filename, response.response))

    print("=========================================================================")
    print("                         SUMMARY OF TEST RESULTS                         ")
    print("=========================================================================")
    for fname, resp in results_history:
        print(f"[{fname}] -> {resp}")
    print("=========================================================================")

if __name__ == "__main__":
    asyncio.run(run_tests())
