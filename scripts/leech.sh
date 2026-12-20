#!/usr/bin/env bash
# Download a video URL, remux to faststart mp4/mkv without re-encoding,
# split into <=1900MiB parts when needed.
# Usage: leech.sh <video_url> <output_basename> [headers_json]
# Produces: parts/part_000 ... and prints part count to parts/count
set -euo pipefail

BROWSER_UA="Mozilla/5.0 (X11; Linux x86_64; rv:109.0) Gecko/20100101 Firefox/116.0"

URL="$1"
OUTBASE="${2:-video}"
HEADERS_JSON="${3:-}"

WORK="$(pwd)/leech_work"
PARTS="$(pwd)/parts"
# clear contents (not the directories themselves: they may be symlinks to a bigger disk)
mkdir -p "$WORK" "$PARTS"
find "$WORK" "$PARTS" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null || true

# background progress reporter: maps download progress into 10-66%
if [[ -n "${PROGRESS_URL:-}" && -n "${JOB_ID:-}" ]]; then
  (
    while sleep 20; do
      frac=""
      if [[ -f "$WORK/expected_size" ]]; then
        exp=$(cat "$WORK/expected_size" 2>/dev/null || echo 0)
        cur=0
        [[ -f "$WORK/raw.bin" ]] && cur=$(stat -c%s "$WORK/raw.bin" 2>/dev/null || echo 0)
        if (( exp > 0 && cur > 0 )); then frac=$(python3 -c "print(min(0.99, $cur/$exp))"); fi
      fi
      if [[ -z "$frac" && -f "$WORK/expected_segs" && -d "$WORK/segs" ]]; then
        exp=$(cat "$WORK/expected_segs" 2>/dev/null || echo 0)
        cur=$(ls "$WORK/segs" 2>/dev/null | wc -l)
        if (( exp > 0 && cur > 0 )); then frac=$(python3 -c "print(min(0.99, $cur/$exp))"); fi
      fi
      if [[ -n "$frac" ]]; then
        pct=$(python3 -c "print(int(10 + 40*$frac))")
        python3 scripts/progress.py "$pct" downloading || true
      fi
    done
  ) &
  PROG_PID=$!
  trap 'kill $PROG_PID 2>/dev/null || true' EXIT
fi

header_args=()
if [[ -n "$HEADERS_JSON" && "$HEADERS_JSON" != "{}" ]]; then
  while IFS= read -r line; do
    header_args+=(-H "$line")
  done < <(python3 -c "
import json, sys
for k, v in json.loads(sys.argv[1]).items():
    print(f'{k}: {v}')
" "$HEADERS_JSON")
fi

lower_url="${URL%%\?*}"
lower_url="${lower_url,,}"

IS_HLS=0
if [[ "$lower_url" == *.m3u8 || "$lower_url" == *.m3u ]]; then
  IS_HLS=1
elif [[ "$lower_url" != *.mp4 && "$lower_url" != *.mkv && "$lower_url" != *.avi && "$lower_url" != *.mov && "$lower_url" != *.ts && "$lower_url" != *.webm ]]; then
  # unknown extension: probe content for HLS playlist signature
  probe_headers=(-s -r 0-64 --max-time 15 -A "$BROWSER_UA")
  for ((i=0; i<${#header_args[@]}; i+=2)); do
    probe_headers+=(-H "${header_args[i+1]}")
  done
  sig=$(curl "${probe_headers[@]}" "$URL" 2>/dev/null | head -c 7 || true)
  if [[ "$sig" == "#EXTM3U" ]]; then
    echo "[leech] content-probe: HLS playlist detected (no .m3u8 extension)"
    IS_HLS=1
  fi
fi

if [[ "$IS_HLS" == "1" ]]; then
  echo "[leech] HLS input detected"
  SEGDIR="$WORK/segs"
  mkdir -p "$SEGDIR"
  curl_flags=(-sS -L --fail --retry 3 --retry-delay 2 -A "$BROWSER_UA")
  for ((i=0; i<${#header_args[@]}; i+=2)); do
    curl_flags+=(-H "${header_args[i+1]}")
  done
  # fetch playlist
  PLAYLIST_URL=$(curl "${curl_flags[@]}" -w '%{url_effective}' -o "$WORK/playlist.m3u8" "$URL")
  # if master playlist, pick highest-bandwidth variant
  if grep -q "EXT-X-STREAM-INF" "$WORK/playlist.m3u8"; then
    VURL=$(python3 - "$WORK/playlist.m3u8" "$PLAYLIST_URL" <<'PYV'
import sys, re
from urllib.parse import urljoin
doc = open(sys.argv[1]).read()
base_url = sys.argv[2]
best, best_bw = None, -1
lines = [l.strip() for l in doc.splitlines() if l.strip()]
for i, l in enumerate(lines):
    if l.startswith("#EXT-X-STREAM-INF"):
        m = re.search(r"BANDWIDTH=(\d+)", l)
        bw = int(m.group(1)) if m else 0
        url = ""
        for nxt in lines[i+1:]:
            if not nxt.startswith("#"):
                url = nxt
                break
        if url and bw > best_bw:
            best, best_bw = url, bw
print(urljoin(base_url, best) if best else "")
PYV
)
    echo "[leech] master playlist, variant: $VURL"
    PLAYLIST_URL=$(curl "${curl_flags[@]}" -w '%{url_effective}' -o "$WORK/playlist.m3u8" "$VURL")
  fi
  # build ordered segment list: EXT-X-MAP init first, then media segs
  python3 - "$WORK/playlist.m3u8" "$PLAYLIST_URL" "$WORK/seglist.txt" <<'PYS'
import sys, re
from urllib.parse import urljoin
doc = open(sys.argv[1]).read()
base_url = sys.argv[2]
segs = []
m = re.search(r'#EXT-X-MAP:URI="([^"]+)"', doc)
if m:
    segs.append(m.group(1))
for line in doc.splitlines():
    line = line.strip()
    if line and not line.startswith("#"):
        segs.append(line)
with open(sys.argv[3], "w") as f:
    for i, u in enumerate(segs):
        f.write(f"{i:08d}\t{urljoin(base_url, u)}\n")
PYS
  NSEG=$(wc -l < "$WORK/seglist.txt" | tr -d ' ')
  echo "[leech] downloading $NSEG segments"
  echo "$NSEG" > "$WORK/expected_segs"
  python3 - "$WORK/seglist.txt" "$SEGDIR" "$BROWSER_UA" "$HEADERS_JSON" <<'PYD' || { echo "[leech] segment download failed"; exit 8; }
import sys, os, subprocess, json, time, random

seglist, segdir, ua, headers_json = sys.argv[1:5]
entries = []
for line in open(seglist):
    line = line.rstrip("\n")
    if not line:
        continue
    idx, url = line.split("\t", 1)
    entries.append((idx, url))

extra_headers = []
try:
    for k, v in json.loads(headers_json or "{}").items():
        if k.lower() == "user-agent":
            continue
        extra_headers.append(f"{k}: {v}".replace("\r", "").replace("\n", ""))
except Exception:
    pass

def q(val):
    return "\"" + str(val).replace("\\", "\\\\").replace("\"", "\\\"").replace("\r", "").replace("\n", "") + "\""

cfg_path = os.path.join(os.path.dirname(segdir), "curl_batch.cfg")

def run_batch(batch, max_par):
    with open(cfg_path, "w") as f:
        for i, (idx, url) in enumerate(batch):
            if i:
                f.write("next\n")
            out = os.path.join(segdir, f"seg_{idx}")
            f.write(f"url = {q(url)}\n")
            f.write(f"output = {q(out)}\n")
            f.write("location\nfail\nsilent\nshow-error\n")
            f.write("connect-timeout = 15\nmax-time = 120\n")
            f.write(f"user-agent = {q(ua)}\n")
            for h in extra_headers:
                f.write(f"header = {q(h)}\n")
            f.write('write-out = "' + idx + '\\t%{http_code}\\n"\n')
    r = subprocess.run(
        ["curl", "--parallel", "--parallel-max", str(max_par), "-K", cfg_path],
        capture_output=True, text=True,
    )
    codes = {}
    for line in r.stdout.splitlines():
        parts = line.split("\t", 1)
        if len(parts) == 2:
            codes[parts[0]] = parts[1].strip()
    failed = []
    rate_limited = False
    for idx, url in batch:
        out = os.path.join(segdir, f"seg_{idx}")
        code = codes.get(idx, "000")
        if code in ("200", "206") and os.path.exists(out) and os.path.getsize(out) > 0:
            continue
        if os.path.exists(out):
            try:
                os.remove(out)
            except OSError:
                pass
        if code in ("403", "429", "502", "503"):
            rate_limited = True
        failed.append((idx, url, code))
    return failed, rate_limited

total = len(entries)
done = 0
concurrency = 12
batch_size = 100
backoffs = [3, 8, 20, 30, 45]

for offset in range(0, total, batch_size):
    pending = entries[offset:offset + batch_size]
    last_failed = []
    for attempt in range(len(backoffs) + 1):
        failed, rate_limited = run_batch(pending, concurrency)
        done += len(pending) - len(failed)
        if not failed:
            if not rate_limited and concurrency < 12:
                concurrency = min(12, concurrency + 2)
            last_failed = []
            break
        last_failed = failed
        if rate_limited:
            concurrency = max(4, concurrency // 2)
        if attempt < len(backoffs):
            wait = backoffs[attempt] + random.random() * 2
            print(f"[hls] {len(failed)} segs failed (par={concurrency}), retrying in {wait:.1f}s", flush=True)
            time.sleep(wait)
            pending = [(idx, url) for idx, url, _ in failed]
    if last_failed:
        for idx, _, code in last_failed[:5]:
            print(f"seg {idx} failed: HTTP {code}")
        print(f"[hls] {len(last_failed)} segments failed")
        sys.exit(1)
    if done % 100 == 0 or done == total:
        print(f"[hls] {done}/{total} (par={concurrency})", flush=True)

try:
    os.remove(cfg_path)
except OSError:
    pass
print(f"[hls] all {total} segments downloaded")
PYD

  # concatenate in order
  INIT=""
  grep -q "EXT-X-MAP" "$WORK/playlist.m3u8" && INIT="fmp4"
  : > "$WORK/combined.bin"
  for f in "$SEGDIR"/seg_*; do cat "$f" >> "$WORK/combined.bin"; done
  if [[ "$INIT" == "fmp4" ]]; then
    echo "[leech] fMP4 HLS: remuxing with faststart for seeking"
    ffmpeg -hide_banner -loglevel warning -y -i "$WORK/combined.bin" -map 0 -c copy -movflags +faststart "$WORK/video.mp4" || \
      mv "$WORK/combined.bin" "$WORK/video.mp4"
    rm -f "$WORK/combined.bin"
    echo "[leech] fMP4 HLS: ready $(du -h "$WORK/video.mp4" | cut -f1)"
  else
    mv "$WORK/combined.bin" "$WORK/combined.ts"
    echo "[leech] TS HLS: remuxing locally"
    ffmpeg -hide_banner -loglevel warning -y -i "$WORK/combined.ts" -map 0 -c copy -bsf:a aac_adtstoasc -movflags +faststart "$WORK/video.mp4" ||     ffmpeg -hide_banner -loglevel warning -y -i "$WORK/combined.ts" -map 0 -c copy -movflags +faststart "$WORK/video.mp4"
  fi
  rm -rf "$SEGDIR"
else
  echo "[leech] direct download"
  cl_headers=(-sI -L --max-time 15 -A "$BROWSER_UA")
  for ((i=0; i<${#header_args[@]}; i+=2)); do
    cl_headers+=(-H "${header_args[i+1]}")
  done
  curl "${cl_headers[@]}" "$URL" 2>/dev/null | grep -i '^content-length:' | tail -1 | tr -dc '0-9' > "$WORK/expected_size" || true
  aria_args=(aria2c -x 16 -s 16 -k 8M --max-tries=5 --retry-wait=3
    --file-allocation=none --console-log-level=warn --summary-interval=30
    -d "$WORK" -o raw.bin)
  for ((i=0; i<${#header_args[@]}; i+=2)); do
    aria_args+=(--header="${header_args[i+1]}")
  done
  "${aria_args[@]}" "$URL" || {
    echo "[leech] aria2 failed, trying ffmpeg direct"
    ffmpeg -hide_banner -loglevel warning -y -i "$URL" -map 0 -c copy -movflags +faststart "$WORK/video.mp4" || \
      ffmpeg -hide_banner -loglevel warning -y -i "$URL" -map 0 -c copy -c:s mov_text -movflags +faststart "$WORK/video.mp4"
  }
  if [[ -f "$WORK/raw.bin" && ! -f "$WORK/video.mp4" && ! -f "$WORK/video.mkv" ]]; then
    fmt=$(ffprobe -v error -show_entries format=format_name -of default=nw=1:nk=1 "$WORK/raw.bin" 2>/dev/null || echo "")
    echo "[leech] probe format: $fmt"
    if [[ "$fmt" == *matroska* ]]; then
      echo "[leech] mkv source: keeping original container (no remux)"
      mv "$WORK/raw.bin" "$WORK/video.mkv"
    elif [[ "$fmt" == *mov* || "$fmt" == *mp4* ]]; then
      echo "[leech] mp4/mov source: keeping original container (no remux)"
      mv "$WORK/raw.bin" "$WORK/video.mp4"
    else
      echo "[leech] remuxing to mp4"
      ffmpeg -hide_banner -loglevel warning -y -i "$WORK/raw.bin" -map 0 -c copy -movflags +faststart "$WORK/video.mp4" || \
      ffmpeg -hide_banner -loglevel warning -y -i "$WORK/raw.bin" -map 0 -c copy -c:s mov_text -movflags +faststart "$WORK/video.mp4" || \
      ffmpeg -hide_banner -loglevel warning -y -i "$WORK/raw.bin" -map 0:v -map 0:a -c copy -movflags +faststart "$WORK/video.mp4" || {
        echo "[leech] remux failed, keeping original container"
        mv "$WORK/raw.bin" "$WORK/video.mp4"
      }
      rm -f "$WORK/raw.bin"
    fi
  fi
fi

VIDEO="$WORK/video.mp4"
if [[ -f "$WORK/video.mkv" ]]; then VIDEO="$WORK/video.mkv"; echo ".mkv" > "$PARTS/ext"; else echo ".mp4" > "$PARTS/ext"; fi
python3 scripts/progress.py 68 processing 2>/dev/null || true
# sanity: require a valid video file with real content
if [[ ! -f "$VIDEO" || $(stat -c %s "$VIDEO" 2>/dev/null || echo 0) -lt 52428800 ]]; then
  echo "[leech] FATAL: no valid video produced (missing or <50MB)"
  echo "no valid video produced — link junk hoac expired" > "$GITHUB_WORKSPACE/failure_reason.txt" 2>/dev/null || echo "no valid video produced" > /tmp/failure_reason.txt
  exit 8
fi

SIZE=$(stat -c%s "$VIDEO")
echo "[leech] final size: $SIZE bytes"

# SKIP_SPLIT=1: leave the whole file for scripts/transcode.py and record its path.
if [[ "${SKIP_SPLIT:-0}" == "1" ]]; then
  echo "$VIDEO" > "$WORK/source_path"
  echo "[leech] source kept for transcoding: $VIDEO"
  exit 0
fi

bash scripts/split.sh "$VIDEO" "$PARTS"
ls -la "$PARTS"
