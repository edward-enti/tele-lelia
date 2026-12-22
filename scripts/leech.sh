#!/usr/bin/env bash
# Download a video URL, remux to faststart mp4/mkv without re-encoding,
# split into <=1900MiB parts when needed.
# Usage: leech.sh <video_url> <output_basename> [headers_json]
# Produces: parts/part_000 ... and prints part count to parts/count
set -euo pipefail

BROWSER_UA="Mozilla/5.0 (X11; Linux x86_64; rv:109.0) Gecko/20100101 Firefox/116.0"
MAX_DOWNLOAD_SEC="${MAX_DOWNLOAD_SEC:-2700}"
export MAX_DOWNLOAD_SEC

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

# Warm per-colo Cloudflare Edge cache for /plx/<b64url> Stremio proxy playlists (e.g. film4k) before content-probe
if [[ "$URL" == *"/plx/"* ]]; then
  PLX_WARM=$(python3 - "$URL" <<'PYPW' 2>/dev/null || true
import sys, base64, re
u = sys.argv[1]
origin, rest = u.split("/plx/", 1)
tok = rest.split("?", 1)[0].split("/", 1)[0]
b64 = tok + "=" * (-len(tok) % 4)
dec = base64.urlsafe_b64decode(b64).decode("utf-8", "ignore")
m = re.search(r"/pl/(movie|series)/([^/?#]+)(?:/(\d+)/(\d+))?", dec)
if m:
    kind, ident, s, e = m.group(1), m.group(2), m.group(3), m.group(4)
    if kind == "series" and ":" not in ident and s and e:
        ident = f"{ident}:{s}:{e}"
    print(f"{origin}/stream/{kind}/{ident}.json")
PYPW
)
  if [[ -n "$PLX_WARM" ]]; then
    echo "[leech] Warming /plx/ edge cache on runner colo: $PLX_WARM"
    curl -sS --max-time 20 -A "$BROWSER_UA" "$PLX_WARM" >/dev/null || true
  fi
fi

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

  # Warm per-colo Cloudflare Edge cache for Movy (/pl/...) from the runner's own colo
  MOVY_WARM=""
  if [[ "$URL" == *"movy"* && "$URL" == *"/pl/"* ]]; then
    MOVY_WARM=$(python3 - "$URL" <<'PYMW' 2>/dev/null || true
import sys, base64, re
u = sys.argv[1]
origin, rest = u.split("/pl/", 1)
rest_noq = rest.split("?", 1)[0]
m = re.search(r"(?:^|/)(movie|series)/([^/?#.]+)", rest_noq)
if m:
    print(f"{origin}/stream/{m.group(1)}/{m.group(2)}.json")
    sys.exit(0)
b64 = rest_noq + "=" * (-len(rest_noq) % 4)
dec = base64.urlsafe_b64decode(b64).decode("utf-8", "ignore")
m = re.search(r"/pl/(movie|series)/([^/?#]+)", dec)
if m:
    print(f"{origin}/stream/{m.group(1)}/{m.group(2)}.json")
PYMW
)
    if [[ -z "$HEADERS_JSON" || "$HEADERS_JSON" == "{}" ]]; then
      HEADERS_JSON='{"Origin":"https://www.movy.sx","Referer":"https://www.movy.sx/"}'
      curl_flags+=(-H "Origin: https://www.movy.sx" -H "Referer: https://www.movy.sx/")
      echo "[leech] Movy default headers applied (Origin/Referer: https://www.movy.sx)"
    fi
    if [[ -n "$MOVY_WARM" ]]; then
      echo "[leech] Warming Movy edge cache on runner colo: $MOVY_WARM"
      curl -sS --max-time 20 -A "$BROWSER_UA" "$MOVY_WARM" >/dev/null || true
    fi
  fi

  download_hls_track() {
    local track_url="$1"
    local track_dir="$2"
    local track_label="$3"
    local out_file="$4"
    local out_kind_file="$5"
    mkdir -p "$track_dir/segs"
    local pl_url
    pl_url=$(curl "${curl_flags[@]}" -w '%{url_effective}' -o "$track_dir/playlist.m3u8" "$track_url") || return 8
    printf "%s" "$pl_url" > "$track_dir/pl_url.txt"
    python3 - "$track_dir/playlist.m3u8" "$pl_url" "$track_dir/seglist.txt" <<'PYS' || return 8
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

    # Fast 5-point HEAD pre-flight + first-segment content probe (fail in ~3s if upstream is 403/404 or dummy WebP/HTML)
    python3 - "$track_dir/seglist.txt" "$track_dir/probe.bin" "$BROWSER_UA" "$HEADERS_JSON" "$track_label" <<'PYP' || return 8
import json, os, subprocess, sys, time

seglist, probe_bin, ua, headers_json, label = sys.argv[1:6]
urls = [l.rstrip("\n").split("\t", 1)[1] for l in open(seglist) if l.strip()]
extra = []
try:
    for k, v in json.loads(headers_json or "{}").items():
        if k.lower() != "user-agent":
            extra += ["-H", f"{k}: {v}"]
except Exception:
    pass

if len(urls) >= 10:
    sample_idxs = sorted({0, len(urls) // 4, len(urls) // 2, (3 * len(urls)) // 4, len(urls) - 1})
    dead = 0
    for si in sample_idxs:
        r = subprocess.run(
            ["curl", "-sS", "-L", "-r", "0-0", "--max-time", "8", "-o", "/dev/null", "-w", "%{http_code}", "-A", ua] + extra + [urls[si]],
            capture_output=True, text=True,
        )
        if r.stdout.strip() in ("403", "404", "410"):
            dead += 1
    if dead >= 2:
        print(f"[leech] FATAL: [{label}] pre-flight probe failed ({dead}/{len(sample_idxs)} sampled segments returned 403/404/410) — aborting fast", flush=True)
        sys.exit(1)

def is_ts(b):
    for off in range(min(2048, max(0, len(b) - 376))):
        if b[off] == 0x47 and b[off + 188] == 0x47 and b[off + 376] == 0x47:
            return True
    return False
def is_mp4(b):
    return any(box in b[:64] for box in (b"ftyp", b"moof", b"styp", b"sidx", b"moov"))
def is_adts(b):
    return len(b) >= 4 and b[0] == 0xFF and (b[1] & 0xF0) == 0xF0

for _try in range(4):
    r0 = subprocess.run(
        ["curl", "-sS", "-L", "--fail", "--max-time", "15", "-A", ua] + extra + ["-o", probe_bin, urls[0]],
        capture_output=True,
    )
    if r0.returncode != 0 or not os.path.exists(probe_bin):
        break
    data = open(probe_bin, "rb").read(4096)
    try:
        os.remove(probe_bin)
    except OSError:
        pass
    if is_ts(data) or is_mp4(data) or is_adts(data):
        break
    head = data[:32]
    is_img = (head.startswith(b"RIFF") and b"WEBP" in head) or head.startswith((b"\x89PNG", b"\xff\xd8\xff", b"GIF8"))
    is_json = head.lstrip().startswith(b"{")
    is_html = head.lstrip().lower().startswith((b"<!doctype", b"<html", b"<?xml")) or is_json
    if is_json and len(data) < 512 and _try < 3:
        print(f"[leech] [{label}] pre-flight hit transient JSON ({len(data)}B, try {_try + 1}/4) — retrying", flush=True)
        time.sleep(2.0 * (_try + 1))
        continue
    if is_img or is_html or len(data) < 256:
        print(f"[leech] FATAL: [{label}] upstream returned non-media segment ({len(data)}B, head={head[:16]!r}) — source blocked or expired", flush=True)
        sys.exit(1)
    break
PYP

    python3 - "$track_dir/seglist.txt" "$track_dir/segs" "$BROWSER_UA" "$HEADERS_JSON" "$track_label" "$pl_url" "$MOVY_WARM" "$track_dir/playlist.m3u8" "$track_dir/pl_url.txt" <<'PYD' || { rc=$?; echo "[leech] [$track_label] segment download failed (rc=$rc)"; return "$rc"; }
import sys, os, re, subprocess, json, time, random
from urllib.parse import urljoin

seglist, segdir, ua, headers_json, label, playlist_url, movy_warm, playlist_file, pl_url_file = sys.argv[1:10]
entries = []
for line in open(seglist):
    line = line.rstrip("\n")
    if not line:
        continue
    idx, url = line.split("\t", 1)
    entries.append((idx, url))

extra_headers = []
extra_cli = []
try:
    for k, v in json.loads(headers_json or "{}").items():
        if k.lower() == "user-agent":
            continue
        hdr = f"{k}: {v}".replace("\r", "").replace("\n", "")
        extra_headers.append(hdr)
        extra_cli += ["-H", hdr]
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
            f.write("connect-timeout = 12\nmax-time = 60\n")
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
    hard_denied = 0
    for idx, url in batch:
        out = os.path.join(segdir, f"seg_{idx}")
        code, ec = results.get(idx, ("000", "1"))
        if code in ("200", "206") and ec == "0" and os.path.exists(out):
            sz = os.path.getsize(out)
            if sz > 0:
                if sz < 512:
                    with open(out, "rb") as _sf:
                        _hd = _sf.read(64).lstrip().lower()
                    if _hd.startswith((b"{", b"<!doctype", b"<html", b"<?xml")):
                        try:
                            os.remove(out)
                        except OSError:
                            pass
                        rate_limited = True
                        failed.append((idx, url, "200-err"))
                        continue
                continue
        if os.path.exists(out):
            try:
                os.remove(out)
            except OSError:
                pass
        if code in ("403", "404", "410"):
            hard_denied += 1
        if code in ("403", "429", "502", "503"):
            rate_limited = True
        failed.append((idx, url, code))
    return failed, rate_limited, hard_denied

def parse_pl_meta(doc):
    sm = re.search(r"#EXT-X-MEDIA-SEQUENCE:(\d+)", doc)
    seq = int(sm.group(1)) if sm else 0
    mm = re.search(r'#EXT-X-MAP:URI="([^"]+)"', doc)
    map_uri = mm.group(1) if mm else None
    media = [ln.strip() for ln in doc.splitlines() if ln.strip() and not ln.strip().startswith("#")]
    return seq, map_uri, media

orig_seq, orig_map_uri, orig_media = parse_pl_meta(open(playlist_file).read()) if os.path.exists(playlist_file) else (0, None, [])
orig_has_map = orig_map_uri is not None

def refresh_playlist_urls():
    if not playlist_url:
        return {}
    if movy_warm:
        subprocess.run(["curl", "-sS", "--max-time", "20", "-A", ua, movy_warm],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(1.5)
    tmp_pl = playlist_file + ".refresh"
    r = subprocess.run(
        ["curl", "-sS", "-L", "--fail", "--max-time", "20", "-w", "%{url_effective}", "-o", tmp_pl, "-A", ua] + extra_cli + [playlist_url],
        capture_output=True, text=True,
    )
    if r.returncode != 0 or not os.path.exists(tmp_pl):
        return {}
    eff_url = r.stdout.strip() or playlist_url
    doc = open(tmp_pl).read()
    new_seq, new_map_uri, new_media = parse_pl_meta(doc)
    new_has_map = new_map_uri is not None
    mapped = {}
    if orig_has_map and new_has_map:
        mapped["00000000"] = urljoin(eff_url, new_map_uri)
    base_idx = 1 if orig_has_map else 0
    for pos, u in enumerate(new_media):
        seq_no = new_seq + pos
        orig_pos = seq_no - orig_seq
        if 0 <= orig_pos < len(orig_media):
            mapped[f"{base_idx + orig_pos:08d}"] = urljoin(eff_url, u)
    if new_seq == orig_seq and new_has_map == orig_has_map and len(new_media) == len(orig_media):
        os.replace(tmp_pl, playlist_file)
        with open(pl_url_file, "w") as pf:
            pf.write(eff_url)
    else:
        try:
            os.remove(tmp_pl)
        except OSError:
            pass
    return mapped

pl_lc = playlist_url.lower()
is_movy = ("movy" in pl_lc) or bool(movy_warm)
is_strict = ("kkphim" in pl_lc) or ("relay.lfmx.app" in pl_lc)
max_par_cap = 6 if is_movy else (8 if is_strict else 16)
concurrency = max_par_cap
batch_size = 100
backoffs = [2.5, 6, 12, 20, 30]

max_dl_sec = int(os.environ.get("MAX_DOWNLOAD_SEC", "2700") or "2700")
dl_deadline = time.monotonic() + max_dl_sec

def check_deadline():
    if max_dl_sec > 0 and time.monotonic() > dl_deadline:
        mins = max(1, max_dl_sec // 60)
        msg = f"download timeout (>{mins}m) — upstream too slow"
        print(f"[hls:{label}] FATAL: {msg}", flush=True)
        ws = os.environ.get("GITHUB_WORKSPACE", "")
        if ws:
            try:
                open(os.path.join(ws, "failure_reason.txt"), "w").write(msg + "\n")
            except OSError:
                pass
        sys.exit(124)

total = len(entries)
done = 0
all_failed = {}

for offset in range(0, total, batch_size):
    check_deadline()
    pending = entries[offset:offset + batch_size]
    last_failed = []
    for attempt in range(len(backoffs) + 1):
        check_deadline()
        failed, rate_limited, hard_denied = run_batch(pending, concurrency)
        succeeded = len(pending) - len(failed)
        done += succeeded
        if not failed:
            if not rate_limited and concurrency < max_par_cap:
                concurrency = min(max_par_cap, concurrency + 1)
            last_failed = []
            break
        last_failed = failed
        # Circuit breaker: if >=10 segs failed with 0 progress and all hard 403/404/410, break to playlist refresh immediately
        if succeeded == 0 and hard_denied >= 10 and hard_denied == len(failed):
            print(f"[hls:{label}] circuit breaker: {hard_denied} hard 403/404/410 with 0 progress — stopping retries", flush=True)
            break
        if rate_limited:
            max_par_cap = max(2, min(max_par_cap, concurrency))
            concurrency = max(2, concurrency // 2)
        if attempt < len(backoffs):
            wait = backoffs[attempt] + random.random() * 1.5
            print(f"[hls:{label}] {len(failed)} segs failed (par={concurrency}), retrying in {wait:.1f}s", flush=True)
            time.sleep(wait)
            pending = [(idx, url) for idx, url, _ in failed]
    for idx, url, code in last_failed:
        all_failed[idx] = (url, code)
    if len(all_failed) >= 20 and done == 0:
        for idx, url in entries[offset + batch_size:]:
            all_failed[idx] = (url, "000")
        break
    if done % 100 == 0 or offset + batch_size >= total:
        print(f"[hls:{label}] {done}/{total} (par={concurrency})", flush=True)

# Recovery rounds: refresh playlist URLs if signed segment links expired mid-download
for rnd in range(1, 3):
    if not all_failed:
        break
    check_deadline()
    print(f"[hls:{label}] recovery round {rnd}/2 for {len(all_failed)} failed segment(s) — refreshing playlist...", flush=True)
    time.sleep(3 * rnd)
    fresh = refresh_playlist_urls()
    todo = [(idx, fresh.get(idx, url)) for idx, (url, _) in sorted(all_failed.items())]
    before = len(all_failed)
    failed, _, _ = run_batch(todo, 4)
    all_failed = {idx: (url, code) for idx, url, code in failed}
    done += before - len(all_failed)
    if len(all_failed) == before:
        print(f"[hls:{label}] aborting early: 0 progress after playlist refresh ({len(all_failed)} failed)", flush=True)
        break

try:
    os.remove(cfg_path)
except OSError:
    pass

if all_failed:
    max_skip = min(3, max(1, total // 100))
    if len(all_failed) <= max_skip and total >= 50:
        print(f"[hls:{label}] WARNING: skipping {len(all_failed)}/{total} permanently failed segment(s): {list(all_failed.keys())}", flush=True)
        for idx in all_failed:
            p = os.path.join(segdir, f"seg_{idx}")
            if os.path.exists(p):
                try:
                    os.remove(p)
                except OSError:
                    pass
    else:
        for idx, (_, code) in list(all_failed.items())[:5]:
            print(f"seg {idx} failed: HTTP {code}")
        print(f"[hls:{label}] {len(all_failed)} segments failed — aborting cleanly")
        sys.exit(1)

print(f"[hls:{label}] downloaded {total - len(all_failed)}/{total} segments")
PYD

    # Decrypt AES-128 HLS segments if playlist uses #EXT-X-KEY:METHOD=AES-128
    if grep -q "METHOD=AES-128" "$track_dir/playlist.m3u8"; then
      echo "[leech] [$track_label] AES-128 HLS detected: decrypting segments"
      pl_url=$(cat "$track_dir/pl_url.txt" 2>/dev/null || echo "$pl_url")
      python3 - "$track_dir/playlist.m3u8" "$pl_url" "$track_dir/segs" "$BROWSER_UA" "$HEADERS_JSON" <<'PYDEC' || return 8
import sys, os, re, json, subprocess
from urllib.parse import urljoin

pl_path, base_url, segdir, ua, headers_json = sys.argv[1:6]
doc = open(pl_path).read()
extra = []
try:
    for k, v in json.loads(headers_json or "{}").items():
        if k.lower() != "user-agent":
            extra += ["-H", f"{k}: {v}"]
except Exception:
    pass

key_cache = {}
def fetch_key_hex(uri):
    u = urljoin(base_url, uri)
    if u not in key_cache:
        kb = subprocess.check_output(["curl", "-sS", "-L", "--fail", "--retry", "3", "-A", ua] + extra + [u])
        if len(kb) != 16:
            raise RuntimeError(f"invalid AES-128 key length {len(kb)}")
        key_cache[u] = kb.hex()
    return key_cache[u]

seq_m = re.search(r"#EXT-X-MEDIA-SEQUENCE:(\d+)", doc)
media_seq = int(seq_m.group(1)) if seq_m else 0
has_map = bool(re.search(r'#EXT-X-MAP:URI="([^"]+)"', doc))
cur_key_uri, cur_iv_hex = None, None
seg_idx = 1 if has_map else 0
seq_num = media_seq
decrypted = 0
map_decrypted = False

for raw in doc.splitlines():
    line = raw.strip()
    if not line:
        continue
    if line.startswith("#EXT-X-KEY:"):
        attrs = line[len("#EXT-X-KEY:"):]
        if "METHOD=NONE" in attrs:
            cur_key_uri, cur_iv_hex = None, None
        elif "METHOD=AES-128" in attrs:
            um = re.search(r'URI="([^"]+)"', attrs)
            cur_key_uri = um.group(1) if um else None
            ivm = re.search(r"IV=0x([0-9a-fA-F]+)", attrs)
            cur_iv_hex = ivm.group(1).zfill(32) if ivm else None
        continue
    def decrypt_file(src_path, key_uri, iv_hex):
        tmp_path = src_path + ".dec"
        r = subprocess.run([
            "openssl", "enc", "-d", "-aes-128-cbc",
            "-K", fetch_key_hex(key_uri), "-iv", iv_hex,
            "-in", src_path, "-out", tmp_path,
        ], capture_output=True)
        if r.returncode != 0:
            try:
                os.remove(tmp_path)
            except OSError:
                pass
            print(f"[hls] AES-128 decrypt failed for {os.path.basename(src_path)} (rc={r.returncode})", flush=True)
            sys.exit(1)
        os.replace(tmp_path, src_path)

    if line.startswith("#EXT-X-MAP:") and has_map and not map_decrypted:
        if cur_key_uri:
            init_path = os.path.join(segdir, "seg_00000000")
            if os.path.exists(init_path):
                decrypt_file(init_path, cur_key_uri, cur_iv_hex or f"{media_seq:032x}")
                decrypted += 1
        map_decrypted = True
        continue
    if line.startswith("#"):
        continue
    if cur_key_uri:
        seg_path = os.path.join(segdir, f"seg_{seg_idx:08d}")
        if os.path.exists(seg_path):
            decrypt_file(seg_path, cur_key_uri, cur_iv_hex or f"{seq_num:032x}")
            decrypted += 1
    seg_idx += 1
    seq_num += 1
print(f"[hls] decrypted {decrypted} AES-128 segments", flush=True)
PYDEC
    fi

    local kind="ts"
    grep -q "EXT-X-MAP" "$track_dir/playlist.m3u8" && kind="fmp4"
    echo "$kind" > "$out_kind_file"
    # Concatenate in order; for TS tracks, strip disguised image prefix before 0x47 sync byte if present
    python3 - "$track_dir/segs" "$out_file" "$kind" <<'PYC' || return 8
import glob, os, sys
segdir, out_file, kind = sys.argv[1:4]
files = sorted(glob.glob(os.path.join(segdir, "seg_*")))
with open(out_file, "wb") as out:
    for p in files:
        data = open(p, "rb").read()
        if kind == "ts" and data and data[0] != 0x47:
            limit = min(65536, max(0, len(data) - 376))
            pos = 0
            while pos <= limit:
                off = data.find(b"\x47", pos, limit + 1)
                if off < 0:
                    break
                if data[off + 188] == 0x47 and data[off + 376] == 0x47:
                    data = data[off:]
                    break
                pos = off + 1
        out.write(data)
PYC
    rm -rf "$track_dir/segs"
  }

  # fetch playlist
  PLAYLIST_URL=$(curl "${curl_flags[@]}" -w '%{url_effective}' -o "$WORK/master.m3u8" "$URL")
  VIDEO_URL="$PLAYLIST_URL"
  AUDIO_URL=""
  AUDIO_LANG="und"
  AUDIO_NAME="Original"
  # if master playlist, pick highest-bandwidth variant + matching EXT-X-MEDIA AUDIO track if present
  if grep -q "EXT-X-STREAM-INF" "$WORK/master.m3u8"; then
    mapfile -t _hls_meta < <(python3 - "$WORK/master.m3u8" "$PLAYLIST_URL" <<'PYV'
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
        if a.get("TYPE") == "AUDIO":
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

chosen_audio, alang, aname = "", "und", "Original"
if best_audio_group and audio_tracks:
    candidates = [a for a in audio_tracks if a.get("GROUP-ID") == best_audio_group]
    if candidates:
        candidates.sort(key=lambda a: (a.get("DEFAULT") == "YES", a.get("AUTOSELECT") == "YES"), reverse=True)
        if candidates[0].get("URI"):
            chosen_audio = urljoin(base_url, candidates[0]["URI"])
            alang = (candidates[0].get("LANGUAGE") or "und").replace("\t", "")
            aname = (candidates[0].get("NAME") or "Original").replace("\t", "")

for val in (urljoin(base_url, best_url) if best_url else "", chosen_audio, alang, aname):
    print(val)
PYV
)
    VIDEO_URL="${_hls_meta[0]:-}"
    AUDIO_URL="${_hls_meta[1]:-}"
    AUDIO_LANG="${_hls_meta[2]:-und}"
    AUDIO_NAME="${_hls_meta[3]:-Original}"
    echo "[leech] master playlist, variant: $VIDEO_URL"
    if [[ -n "$AUDIO_URL" ]]; then
      echo "[leech] separate audio track detected ($AUDIO_NAME / $AUDIO_LANG): $AUDIO_URL"
    fi
  fi

  download_hls_track "$VIDEO_URL" "$WORK/track_v" "video" "$WORK/video_in.bin" "$WORK/video_kind" || {
    [[ -s "$GITHUB_WORKSPACE/failure_reason.txt" ]] || echo "upstream returned invalid or blocked HLS stream" > "$GITHUB_WORKSPACE/failure_reason.txt" 2>/dev/null || true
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
    ts_flags=()
    if ! grep -q "EXT-X-DISCONTINUITY" "$WORK/track_v/playlist.m3u8" "$WORK/track_a/playlist.m3u8" 2>/dev/null; then
      ts_flags=(-copyts -start_at_zero)
    fi
    meta_flags=(-disposition:a:0 default -metadata:s:a:0 "language=${AUDIO_LANG:-und}" -metadata:s:a:0 "title=${AUDIO_NAME:-Original}")
    echo "[leech] muxing separate HLS video ($VKIND) + audio ($AKIND) with faststart"
    if [[ "$AKIND" == "ts" ]]; then
      ffmpeg -hide_banner -loglevel warning -y "${ts_flags[@]}" -i "$VIN" -i "$AIN" -map 0:v:0 -map 1:a:0 -c copy -bsf:a aac_adtstoasc -movflags +faststart "${meta_flags[@]}" "$WORK/video.mp4" || \
        ffmpeg -hide_banner -loglevel warning -y -i "$VIN" -i "$AIN" -map 0:v:0 -map 1:a:0 -c copy -movflags +faststart "${meta_flags[@]}" "$WORK/video.mp4"
    else
      ffmpeg -hide_banner -loglevel warning -y "${ts_flags[@]}" -i "$VIN" -i "$AIN" -map 0:v:0 -map 1:a:0 -c copy -movflags +faststart "${meta_flags[@]}" "$WORK/video.mp4" || \
        ffmpeg -hide_banner -loglevel warning -y -i "$VIN" -i "$AIN" -map 0:v:0 -map 1:a:0 -c copy -bsf:a aac_adtstoasc -movflags +faststart "${meta_flags[@]}" "$WORK/video.mp4"
    fi
    rm -f "$VIN" "$AIN"
    echo "[leech] HLS video+audio ready $(du -h "$WORK/video.mp4" | cut -f1)"
  elif [[ "$VKIND" == "fmp4" ]]; then
    echo "[leech] fMP4 HLS: remuxing with faststart for seeking"
    ffmpeg -hide_banner -loglevel warning -y -i "$WORK/video_in.bin" -map 0:v -map 0:a? -c copy -movflags +faststart "$WORK/video.mp4"
    rm -f "$WORK/video_in.bin"
    echo "[leech] fMP4 HLS: ready $(du -h "$WORK/video.mp4" | cut -f1)"
  else
    mv "$WORK/video_in.bin" "$WORK/combined.ts"
    echo "[leech] TS HLS: remuxing locally"
    ffmpeg -hide_banner -loglevel warning -y -i "$WORK/combined.ts" -map 0:v -map 0:a? -c copy -bsf:a aac_adtstoasc -movflags +faststart "$WORK/video.mp4" || \
      ffmpeg -hide_banner -loglevel warning -y -i "$WORK/combined.ts" -map 0:v -map 0:a? -c copy -movflags +faststart "$WORK/video.mp4"
    rm -f "$WORK/combined.ts"
  fi
  if [[ ! -s "$WORK/video.mp4" ]] || ! ffprobe -v error -select_streams v:0 -show_entries stream=codec_name -of csv=p=0 "$WORK/video.mp4" | grep -q .; then
    echo "[leech] ERROR: ffprobe found no valid video stream after HLS remux"
    echo "no valid video stream after HLS remux" > "$GITHUB_WORKSPACE/failure_reason.txt" 2>/dev/null || true
    exit 11
  fi
else
  echo "[leech] direct download"
  cl_headers=(-sI -L --max-time 15 -A "$BROWSER_UA")
  for ((i=0; i<${#header_args[@]}; i+=2)); do
    cl_headers+=(-H "${header_args[i+1]}")
  done
  curl "${cl_headers[@]}" "$URL" 2>/dev/null | grep -i '^content-length:' | tail -1 | tr -dc '0-9' > "$WORK/expected_size" || true
  aria_conn=16
  aria_tries=8
  aria_wait=4
  if [[ "$URL" == *xem20* || "$URL" == */play/* ]]; then
    aria_conn=4
    aria_tries=12
    aria_wait=5
    echo "[leech] Proxy/xem20 source detected: using $aria_conn connections with resume"
  fi
  aria_hdrs=()
  for ((i=0; i<${#header_args[@]}; i+=2)); do
    aria_hdrs+=(--header="${header_args[i+1]}")
  done
  aria_args=(aria2c -c --auto-file-renaming=false -x "$aria_conn" -s "$aria_conn" -k 8M
    --max-tries="$aria_tries" --retry-wait="$aria_wait"
    --file-allocation=none --console-log-level=warn --summary-interval=30
    -d "$WORK" -o raw.bin "${aria_hdrs[@]}")
  dl_start_epoch=$(date +%s)
  dl_timeout_fail() {
    local mins=$(( MAX_DOWNLOAD_SEC / 60 ))
    (( mins < 1 )) && mins=1
    echo "[leech] FATAL: download timeout (>${mins}m) — upstream too slow"
    echo "download timeout (>${mins}m) — upstream too slow" > "$GITHUB_WORKSPACE/failure_reason.txt" 2>/dev/null || true
    exit 124
  }
  run_with_dl_limit() {
    local left=$(( MAX_DOWNLOAD_SEC - ($(date +%s) - dl_start_epoch) ))
    if (( left <= 0 )); then dl_timeout_fail; fi
    local rc=0
    timeout "$left" "$@" || rc=$?
    if (( rc == 124 )); then dl_timeout_fail; fi
    return "$rc"
  }
  run_with_dl_limit "${aria_args[@]}" "$URL" || {
    echo "[leech] aria2 first pass failed, retrying with 2 connections (resume) after 10s"
    sleep 10
    run_with_dl_limit aria2c -c --auto-file-renaming=false -x 2 -s 2 -k 8M --max-tries=10 --retry-wait=8 \
      --file-allocation=none --console-log-level=warn --summary-interval=30 \
      -d "$WORK" -o raw.bin "${aria_hdrs[@]}" "$URL"
  } || {
    echo "[leech] aria2 failed, trying ffmpeg direct"
    run_with_dl_limit ffmpeg -hide_banner -loglevel warning -y -i "$URL" -map 0 -c copy -movflags +faststart "$WORK/video.mp4" || \
      run_with_dl_limit ffmpeg -hide_banner -loglevel warning -y -i "$URL" -map 0 -c copy -c:s mov_text -movflags +faststart "$WORK/video.mp4"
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
