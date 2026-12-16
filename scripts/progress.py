#!/usr/bin/env python3
"""Report job progress to the TeleHub VPS. No-op if env not configured.
Usage: progress.py <percent 0-100> [stage]
"""
import json
import os
import sys
import urllib.request

def main():
    url = os.environ.get("PROGRESS_URL", "").strip()
    job_id = os.environ.get("JOB_ID", "").strip()
    if not url or not job_id:
        return
    try:
        pct = int(float(sys.argv[1]))
    except Exception:
        return
    stage = (sys.argv[2] if len(sys.argv) > 2 else "") or "downloading"
    payload = {"job_id": job_id, "progress": max(0, min(99, pct)), "stage": stage}
    try:
        req = urllib.request.Request(
            url,
            data=json.dumps(payload).encode(),
            headers={"Content-Type": "application/json", "X-API-Key": os.environ.get("VPS_API_KEY", ""), "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) TeleLeech/1.0"},
        )
        urllib.request.urlopen(req, timeout=8)
    except Exception:
        pass

if __name__ == "__main__":
    main()
