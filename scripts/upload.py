#!/usr/bin/env python3
"""Upload video parts to a Telegram channel using pyrofork, multi-bot rotation.

Usage:
  python3 upload.py --channel CHANNEL_ID --caption-file caption.txt part1 part2 ...

Env:
  TG_API_ID, TG_API_HASH
  TG_BOT_TOKEN (bot 1) + optional TG_BOT_TOKEN_2..TG_BOT_TOKEN_4, or TG_BOT_TOKENS comma-separated.
  TG_SESSION_STRING fallback when no bot token at all.
"""
import argparse
import asyncio
import math
import os
import re
import sys
import time

from pyrogram import Client, raw
from pyrogram.errors import FloodWait
from pyrogram.session import Session

# Parallel upload of one file: CONNECTIONS media sessions x INFLIGHT requests each, 512 KB parts
# (pyrofork's save_file uses a single connection with 4 requests, ~2.5-3 MB/s per file from GitHub runners).
PART = 512 * 1024
CONNECTIONS = int(os.environ.get("UPLOAD_CONNECTIONS", "2"))
INFLIGHT = int(os.environ.get("UPLOAD_INFLIGHT", "4"))
PART_RETRIES = 6


def human(n: float) -> str:
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024 or unit == "GB":
            return f"{n:.1f}{unit}"
        n /= 1024
    return f"{n:.1f}GB"


def collect_tokens() -> list:
    tokens = []
    blob = os.environ.get("TG_BOT_TOKENS", "").strip()
    if blob:
        tokens.extend(t.strip() for t in blob.split(",") if t.strip())
    first = os.environ.get("TG_BOT_TOKEN", "").strip()
    if first and first not in tokens:
        tokens.insert(0, first)
    numbered = []
    for key, val in os.environ.items():
        m = re.fullmatch(r"TG_BOT_TOKEN_(\d+)", key)
        if m and val.strip():
            numbered.append((int(m.group(1)), val.strip()))
    for _i, t in sorted(numbered):
        if t not in tokens:
            tokens.append(t)
    return tokens


UPLOAD_TOTAL = {"bytes": 0, "done_bytes": 0, "base": 0}


def report_upload_progress(cur_extra: int = 0) -> None:
    if not os.environ.get("PROGRESS_URL") or not os.environ.get("JOB_ID"):
        return
    total = UPLOAD_TOTAL["bytes"]
    if total <= 0:
        return
    frac = min(0.99, (UPLOAD_TOTAL["done_bytes"] + cur_extra) / total)
    pct = 70 + int(28 * frac)
    os.system(f"python3 scripts/progress.py {pct} uploading >/dev/null 2>&1 &")


async def fast_save_file(app: Client, path: str, progress) -> "raw.types.InputFileBig":
    """Uploads every 512 KB part of `path` over several connections; each part is retried, so a part that
    keeps failing fails the whole file (pyrofork only logs it and returns a broken file)."""
    size = os.path.getsize(path)
    total_parts = math.ceil(size / PART)
    file_id = app.rnd_id()
    dc_id, auth_key, test_mode = await app.storage.dc_id(), await app.storage.auth_key(), await app.storage.test_mode()
    conns = max(1, min(CONNECTIONS, math.ceil(total_parts / 32)))  # small files: fewer connections to open
    sessions = [Session(app, dc_id, auth_key, test_mode, is_media=True) for _ in range(conns)]
    await asyncio.gather(*(s.start() for s in sessions))
    fd = os.open(path, os.O_RDONLY)
    queue: asyncio.Queue = asyncio.Queue()
    for i in range(total_parts):
        queue.put_nowait(i)
    done = [0]
    failure: list = []

    async def worker(session: Session):
        while not failure:
            try:
                i = queue.get_nowait()
            except asyncio.QueueEmpty:
                return
            data = os.pread(fd, PART, i * PART)
            rpc = raw.functions.upload.SaveBigFilePart(file_id=file_id, file_part=i, file_total_parts=total_parts, bytes=data)
            for attempt in range(PART_RETRIES):
                try:
                    if await session.invoke(rpc, timeout=60):
                        break
                except FloodWait as e:
                    await asyncio.sleep(e.value + 1)
                except Exception as e:
                    if attempt == PART_RETRIES - 1:
                        failure.append(f"part {i}: {str(e)[:100]}")
                        return
                    await asyncio.sleep(1 + attempt * 2)
            else:
                failure.append(f"part {i}: not acknowledged")
                return
            done[0] += len(data)
            progress(done[0], size)

    try:
        await asyncio.gather(*(worker(s) for s in sessions for _ in range(max(1, INFLIGHT))))
    finally:
        os.close(fd)
        await asyncio.gather(*(s.stop() for s in sessions), return_exceptions=True)
    if failure:
        raise RuntimeError(f"upload failed: {failure[0]}")
    return raw.types.InputFileBig(id=file_id, parts=total_parts, name=os.path.basename(path))


async def send_uploaded(app: Client, channel: int, file, name: str, caption: str) -> int:
    random_id = app.rnd_id()
    r = await app.invoke(raw.functions.messages.SendMedia(
        peer=await app.resolve_peer(channel),
        media=raw.types.InputMediaUploadedDocument(
            file=file, mime_type="application/octet-stream", force_file=True,
            attributes=[raw.types.DocumentAttributeFilename(file_name=name)]),
        message=caption, random_id=random_id))
    for u in getattr(r, "updates", []):
        if isinstance(u, raw.types.UpdateMessageID) and u.random_id == random_id:
            return u.id
    for u in getattr(r, "updates", []):
        if isinstance(u, (raw.types.UpdateNewChannelMessage, raw.types.UpdateNewMessage)):
            return u.message.id
    raise RuntimeError("sent, but no message id in the response")


async def upload_part(app: Client, channel: int, path: str, caption: str, bot_idx: int) -> dict:
    size = os.path.getsize(path)
    name = os.path.basename(path)
    print(f"[upload] start {name} ({human(size)}) bot{bot_idx + 1}", flush=True)
    t0 = time.time()
    last_log = [0.0]
    part_base = [0]

    def progress(cur: int, total: int) -> None:
        now = time.time()
        if now - last_log[0] >= 20:
            last_log[0] = now
            print(f"[upload] {name}: {human(cur)}/{human(total)}", flush=True)
            report_upload_progress(cur)
        if cur >= total:
            UPLOAD_TOTAL["done_bytes"] += total - part_base[0]
            part_base[0] = total
            report_upload_progress(0)

    if size > 10 * 1024 * 1024:
        msg_id = await send_uploaded(app, channel, await fast_save_file(app, path, progress), name, caption)
    else:
        msg_id = (await app.send_document(channel, path, caption=caption, file_name=name, force_document=True,
                                          parse_mode=None, progress=progress)).id
    took = max(time.time() - t0, 0.001)
    print(f"[upload] done {name} -> message_id={msg_id} (bot{bot_idx + 1}) {human(size / took)}/s", flush=True)
    return {"part": name, "message_id": msg_id, "size": size}


async def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--channel", required=True)
    ap.add_argument("--caption-file", required=True)
    ap.add_argument("parts", nargs="+")
    args = ap.parse_args()

    api_id = int(os.environ["TG_API_ID"])
    api_hash = os.environ["TG_API_HASH"]
    tokens = collect_tokens()
    session = os.environ.get("TG_SESSION_STRING", "").strip()
    caption = open(args.caption_file, encoding="utf-8").read().strip()
    channel = int(args.channel)

    if not tokens and not session:
        print("[upload] FATAL: no bot token or session string", flush=True)
        return 2

    # one client per bot (or single session client)
    # only use as many bots as there are parts — fewer simultaneous authorizations per job.
    # rotate the starting bot by job content so concurrent jobs spread across the pool.
    use_tokens = tokens
    # it nhat 3 bot moi job ke ca khi chi co 1 part — bot chinh dinh flood/loi thi con bot du phong,
    # truoc day file 1 part chi co dung 1 bot nen chet dung khi bot do bi rate-limit
    want = max(len(args.parts), min(3, len(tokens)))
    if tokens and len(tokens) > want:
        offset = hash(args.parts[0]) % len(tokens)
        use_tokens = [tokens[(offset + i) % len(tokens)] for i in range(want)]
    clients = []
    if use_tokens:
        for i, tok in enumerate(use_tokens):
            clients.append(Client(f"leech-bot{i + 1}", api_id=api_id, api_hash=api_hash, bot_token=tok,
                                  in_memory=True, no_updates=True, sleep_threshold=900))
    else:
        clients.append(Client("leech-runner", api_id=api_id, api_hash=api_hash, session_string=session,
                              in_memory=True, no_updates=True, sleep_threshold=900))

    print(f"[upload] {len(clients)} uploader(s) for {len(args.parts)} part(s)", flush=True)
    results = [None] * len(args.parts)
    UPLOAD_TOTAL["bytes"] = sum(os.path.getsize(p) for p in args.parts)
    report_upload_progress(0)

    async def worker(idx: int, path: str):
        # primary bot round-robin; on failure try each other bot once
        order = [clients[(idx + off) % len(clients)] for off in range(len(clients))]
        last_err = None
        for app in order:
            bot_idx = clients.index(app)
            try:
                results[idx] = await upload_part(app, channel, path, caption, bot_idx)
                return
            except Exception as e:
                last_err = e
                print(f"[upload] {os.path.basename(path)} failed on bot{bot_idx + 1}: {str(e)[:120]} — trying next", flush=True)
                await asyncio.sleep(5)
        raise last_err or RuntimeError("upload failed on all bots")

    # connect clients; drop bots that fail authorization instead of dying
    live = []
    for c in clients:
        try:
            await c.start()
            live.append(c)
        except Exception as e:
            # Telegram rate-limit auth.ImportBotAuthorization theo IP runner — doi dung wait roi retry 1 lan
            m = re.search(r"FLOOD_WAIT_(\d+)", str(e))
            retried = False
            if m:
                wait_s = min(int(m.group(1)), 90)
                print(f"[upload] bot auth flood-wait {m.group(1)}s — sleeping {wait_s}s then retry once", flush=True)
                await asyncio.sleep(wait_s)
                try:
                    await c.start()
                    live.append(c)
                    retried = True
                except Exception as e2:
                    print(f"[upload] bot still failing after retry: {str(e2)[:100]} — skipping it", flush=True)
            if not retried and not m:
                print(f"[upload] a bot failed to authorize: {str(e)[:100]} — skipping it", flush=True)
    clients[:] = live
    if not clients:
        print("[upload] FATAL: no bot could authorize", flush=True)
        return 3
    try:
        # one part per bot at a time: each part already uses CONNECTIONS x INFLIGHT parallel requests
        sem = asyncio.Semaphore(max(1, len(clients)))

        async def bounded(idx, path):
            async with sem:
                await worker(idx, path)

        await asyncio.gather(*(bounded(i, p) for i, p in enumerate(args.parts)))
    finally:
        for c in clients:
            try:
                await c.stop()
            except Exception:
                pass

    import json
    with open(os.environ.get("PARTS_JSON", "parts.json"), "w", encoding="utf-8") as f:
        json.dump(results, f)
    print("[upload] all parts uploaded", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
