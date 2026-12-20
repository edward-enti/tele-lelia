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
  curl_flags=(-sS -L --fail --retry 3 --retry-delay 2 -A "$BROWSER_UA")
  for ((i=0; i<${#header_args[@]}; i+=2)); do
    curl_flags+=(-H "${header_args[i+1]}")
  done

  download_hls_track() {
    local track_url="$1"
    local track_dir="$2"
    local track_label="$3"
    local out_file="$4"
    local out_kind_file="$5"
    mkdir -p "$track_dir/segs"
    local pl_url
    pl_url=$(curl "${curl_flags[@]}" -w '%{url_effective}' -o "$track_dir/playlist.m3u8" "$track_url")
    python3 - "$track_dir/playlist.m3u8" "$pl_url" "$track_dir/seglist.txt" <<'PYS'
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
    local nseg
    nseg=$(wc -l < "$track_dir/seglist.txt" | tr -d ' ')
    echo "[leech] [$track_label] downloading $nseg segments"
    if [[ "$track_label" == "video" ]]; then
      echo "$nseg" > "$WORK/expected_segs"
      ln -sfn "$track_dir/segs" "$WORK/segs"
    fi
    if (( nseg == 0 )); then
      echo "[leech] FATAL: [$track_label] playlist has 0 segments"
      return 8
    fi

    # Probe first segment early so dead/blocked relays returning 72B WebP/HTML fail fast
    local first_url
    first_url=$(head -n1 "$track_dir/seglist.txt" | cut -f2-)
    if curl "${curl_flags[@]}" -o "$track_dir/probe.bin" "$first_url" 2>/dev/null; then
      python3 - "$track_dir/probe.bin" "$track_label" <<'PYP' || return 8
import sys
data = open(sys.argv[1], "rb").read(4096)
label = sys.argv[2]
def is_ts(b):
    for off in range(min(2048, max(0, len(b) - 376))):
        if b[off] == 0x47 and b[off + 188] == 0x47 and b[off + 376] == 0x47:
            return True
    return False
def is_mp4(b):
    return any(box in b[:64] for box in (b"ftyp", b"moof", b"styp", b"sidx", b"moov"))
def is_adts(b):
    return len(b) >= 4 and b[0] == 0xFF and (b[1] & 0xF0) == 0xF0
if not is_ts(data) and not is_mp4(data) and not is_adts(data):
    head = data[:32]
    is_img = (head.startswith(b"RIFF") and b"WEBP" in head) or head.startswith((b"\x89PNG", b"\xff\xd8\xff", b"GIF8"))
    is_html = head.lstrip().lower().startswith((b"<!doctype", b"<html", b"<?xml", b"{"))
    if is_img or is_html or len(data) < 256:
        print(f"[leech] FATAL: [{label}] upstream returned non-media segment ({len(data)}B, head={head[:16]!r}) — source blocked or expired")
        sys.exit(1)
PYP
      rm -f "$track_dir/probe.bin"
    fi

    python3 - "$track_dir/seglist.txt" "$track_dir/segs" "$BROWSER_UA" "$HEADERS_JSON" "$track_label" <<'PYD' || { echo "[leech] [$track_label] segment download failed"; return 8; }
import sys, os, subprocess, json, time, random

seglist, segdir, ua, headers_json, label = sys.argv[1:6]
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
            f.write('write-out = "' + idx + '\\t%{http_code}\\t%{exitcode}\\n"\n')
    r = subprocess.run(
        ["curl", "--parallel", "--parallel-max", str(max_par), "-K", cfg_path],
        capture_output=True, text=True,
    )
    results = {}
    for line in r.stdout.splitlines():
        parts = line.split("\t")
        if len(parts) >= 3:
            results[parts[0]] = (parts[1].strip(), parts[2].strip())
    failed = []
    rate_limited = False
    for idx, url in batch:
        out = os.path.join(segdir, f"seg_{idx}")
        code, ec = results.get(idx, ("000", "1"))
        if code in ("200", "206") and ec == "0" and os.path.exists(out) and os.path.getsize(out) > 0:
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
            print(f"[hls:{label}] {len(failed)} segs failed (par={concurrency}), retrying in {wait:.1f}s", flush=True)
            time.sleep(wait)
            pending = [(idx, url) for idx, url, _ in failed]
    if last_failed:
        for idx, _, code in last_failed[:5]:
            print(f"seg {idx} failed: HTTP {code}")
        print(f"[hls:{label}] {len(last_failed)} segments failed")
        sys.exit(1)
    if done % 100 == 0 or done == total:
        print(f"[hls:{label}] {done}/{total} (par={concurrency})", flush=True)

try:
    os.remove(cfg_path)
except OSError:
    pass
print(f"[hls:{label}] all {total} segments downloaded")
PYD

    local kind="ts"
    grep -q "EXT-X-MAP" "$track_dir/playlist.m3u8" && kind="fmp4"
    echo "$kind" > "$out_kind_file"
    # Concatenate in order; for TS tracks, strip disguised image prefix before 0x47 sync byte if present
    python3 - "$track_dir/segs" "$out_file" "$kind" <<'PYC'
import glob, os, sys
segdir, out_file, kind = sys.argv[1:4]
files = sorted(glob.glob(os.path.join(segdir, "seg_*")))
with open(out_file, "wb") as out:
    for p in files:
        data = open(p, "rb").read()
        if kind == "ts" and data and data[0] != 0x47:
            limit = min(4096, max(0, len(data) - 376))
            for off in range(limit):
                if data[off] == 0x47 and data[off + 188] == 0x47 and data[off + 376] == 0x47:
                    data = data[off:]
                    break
        out.write(data)
PYC
    rm -rf "$track_dir/segs"
  }

  # fetch playlist
  PLAYLIST_URL=$(curl "${curl_flags[@]}" -w '%{url_effective}' -o "$WORK/master.m3u8" "$URL")
  VIDEO_URL="$PLAYLIST_URL"
  AUDIO_URL=""
  # if master playlist, pick highest-bandwidth variant + matching EXT-X-MEDIA AUDIO track if present
  if grep -q "EXT-X-STREAM-INF" "$WORK/master.m3u8"; then
    IFS=$'\t' read -r VIDEO_URL AUDIO_URL < <(python3 - "$WORK/master.m3u8" "$PLAYLIST_URL" <<'PYV'
import sys, re
from urllib.parse import urljoin
doc = open(sys.argv[1]).read()
base_url = sys.argv[2]
lines = [l.strip() for l in doc.splitlines() if l.strip()]

def parse_attrs(line):
    out = {}
    body = line.split(":", 1)[1] if ":" in line else ""
    for m in re.finditer(r'([A-Z0-9-]+)=("([^"]*)"|([^,]*))', body):
        out[m.group(1)] = m.group(3) if m.group(3) is not None else m.group(4)
    return out

audio_tracks = []
for l in lines:
    if l.startswith("#EXT-X-MEDIA:"):
        a = parse_attrs(l)
        if a.get("TYPE") == "AUDIO" and a.get("URI"):
            audio_tracks.append(a)

best_url, best_bw, best_audio_group = None, -1, ""
for i, l in enumerate(lines):
    if l.startswith("#EXT-X-STREAM-INF"):
        a = parse_attrs(l)
        bw = int(a.get("BANDWIDTH", "0") or "0")
        url = ""
        for nxt in lines[i+1:]:
            if not nxt.startswith("#"):
                url = nxt
                break
        if url and bw > best_bw:
            best_url, best_bw, best_audio_group = url, bw, a.get("AUDIO", "")

chosen_audio = ""
if audio_tracks:
    candidates = [a for a in audio_tracks if not best_audio_group or a.get("GROUP-ID") == best_audio_group] or audio_tracks
    candidates.sort(key=lambda a: (a.get("DEFAULT") == "YES", a.get("AUTOSELECT") == "YES"), reverse=True)
    chosen_audio = urljoin(base_url, candidates[0]["URI"])

print((urljoin(base_url, best_url) if best_url else "") + "\t" + chosen_audio)
PYV
)
    echo "[leech] master playlist, variant: $VIDEO_URL"
    if [[ -n "$AUDIO_URL" ]]; then
      echo "[leech] separate audio track detected: $AUDIO_URL"
    fi
  fi

  download_hls_track "$VIDEO_URL" "$WORK/track_v" "video" "$WORK/video_in.bin" "$WORK/video_kind" || {
    echo "upstream returned invalid or blocked HLS stream" > "$GITHUB_WORKSPACE/failure_reason.txt" 2>/dev/null || true
    exit 8
  }
  VKIND=$(cat "$WORK/video_kind")

  if [[ -n "$AUDIO_URL" ]]; then
    download_hls_track "$AUDIO_URL" "$WORK/track_a" "audio" "$WORK/audio_in.bin" "$WORK/audio_kind" || {
      echo "failed to download separate HLS audio track" > "$GITHUB_WORKSPACE/failure_reason.txt" 2>/dev/null || true
      exit 8
    }
    AKIND=$(cat "$WORK/audio_kind")
    VIN="$WORK/video_in.bin"; [[ "$VKIND" == "ts" ]] && { mv "$VIN" "$WORK/video_in.ts"; VIN="$WORK/video_in.ts"; }
    AIN="$WORK/audio_in.bin"; [[ "$AKIND" == "ts" ]] && { mv "$AIN" "$WORK/audio_in.ts"; AIN="$WORK/audio_in.ts"; }
    echo "[leech] muxing separate HLS video ($VKIND) + audio ($AKIND) with faststart"
    if [[ "$AKIND" == "ts" ]]; then
      ffmpeg -hide_banner -loglevel warning -y -i "$VIN" -i "$AIN" -map 0:v:0 -map 1:a:0 -c copy -bsf:a aac_adtstoasc -movflags +faststart "$WORK/video.mp4" || \
        ffmpeg -hide_banner -loglevel warning -y -i "$VIN" -i "$AIN" -map 0:v:0 -map 1:a:0 -c copy -movflags +faststart "$WORK/video.mp4"
    else
      ffmpeg -hide_banner -loglevel warning -y -i "$VIN" -i "$AIN" -map 0:v:0 -map 1:a:0 -c copy -movflags +faststart "$WORK/video.mp4" || \
        ffmpeg -hide_banner -loglevel warning -y -i "$VIN" -i "$AIN" -map 0:v:0 -map 1:a:0 -c copy -bsf:a aac_adtstoasc -movflags +faststart "$WORK/video.mp4"
    fi
    rm -f "$VIN" "$AIN"
    echo "[leech] HLS video+audio ready $(du -h "$WORK/video.mp4" | cut -f1)"
  elif [[ "$VKIND" == "fmp4" ]]; then
    echo "[leech] fMP4 HLS: remuxing with faststart for seeking"
    ffmpeg -hide_banner -loglevel warning -y -i "$WORK/video_in.bin" -map 0:v -map 0:a? -c copy -movflags +faststart "$WORK/video.mp4" || \
      mv "$WORK/video_in.bin" "$WORK/video.mp4"
    rm -f "$WORK/video_in.bin"
    echo "[leech] fMP4 HLS: ready $(du -h "$WORK/video.mp4" | cut -f1)"
  else
    mv "$WORK/video_in.bin" "$WORK/combined.ts"
    echo "[leech] TS HLS: remuxing locally"
    ffmpeg -hide_banner -loglevel warning -y -i "$WORK/combined.ts" -map 0:v -map 0:a? -c copy -bsf:a aac_adtstoasc -movflags +faststart "$WORK/video.mp4" || \
      ffmpeg -hide_banner -loglevel warning -y -i "$WORK/combined.ts" -map 0:v -map 0:a? -c copy -movflags +faststart "$WORK/video.mp4"
    rm -f "$WORK/combined.ts"
  fi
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
