"""Screenshot the FUXA HMI at 2x. Run in the Playwright container on the rig (see README.md here).
usage: python shoot.py <out-name> [wait-seconds]   env FUXA_URL (default http://10.1.2.71:1881/)"""
import os, sys
from playwright.sync_api import sync_playwright
name = sys.argv[1]; wait = float(sys.argv[2]) if len(sys.argv) > 2 else 6
url = os.environ.get("FUXA_URL", "http://10.1.2.71:1881/")
with sync_playwright() as p:
    b = p.chromium.launch()
    pg = b.new_page(viewport={"width": 1280, "height": 720}, device_scale_factor=2)
    pg.goto(url, wait_until="load")
    pg.wait_for_timeout(wait * 1000)
    pg.screenshot(path=f"/out/{name}.png")
    b.close()
