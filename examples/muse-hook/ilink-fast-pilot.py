#!/usr/bin/env python3
"""Fast path for the WeChat pilot worker: one tool round to claim a batch,
one to reply. Cuts per-message model round-trips (the dominant latency).

claim : kill-switch check, atomic pending->processing, owner filter,
        typing indicator (background), last-3 send-ledger summary,
        memory-brief staleness flag. Prints msgs WITHOUT context_token /
        from_user_id (reply reads them from processing itself).
reply : text on stdin, --key required; sends via ilink.py using the
        processing batch's owner/token, deletes processing on success,
        reports whether a new pending batch arrived meanwhile.
brief-status : prints BRIEF_OK / BRIEF_STALE / BRIEF_MISSING.

Env: PILOT_DIR (default ~/workspace/wechat-bridge-pilot),
     ILINK_DATA_DIR / ILINK_HOOK_STATE_DIR override data/state dirs,
     ILINK_FAST_NO_TYPING=1, ILINK_FAST_DRY=1 (reply does not send).
No credential values are ever printed.
"""
import json
import os
import subprocess
import sys
import time

PILOT = os.environ.get("PILOT_DIR", os.path.expanduser("~/workspace/wechat-bridge-pilot"))
DATA = os.environ.get("ILINK_DATA_DIR", os.path.join(PILOT, "data"))
STATE = os.environ.get("ILINK_HOOK_STATE_DIR", os.path.join(PILOT, "state"))
PENDING = os.path.join(STATE, "ilink-pending.json")
PROCESSING = os.path.join(STATE, "ilink-processing.json")
CLAIM = os.path.join(STATE, "ilink-wake-claim.json")
BRIEF = os.path.join(PILOT, "memory-brief.md")
MEMORY = os.path.expanduser("~/MEMORY.md")
PY = os.path.join(PILOT, "venv", "bin", "python")
ILINK = os.path.join(PILOT, "repo", "ilink.py")
STALE_PROCESSING_SECS = 180


def brief_status():
    try:
        b = os.path.getmtime(BRIEF)
    except OSError:
        return "BRIEF_MISSING"
    try:
        m = os.path.getmtime(MEMORY)
    except OSError:
        return "BRIEF_OK"
    return "BRIEF_STALE" if m > b else "BRIEF_OK"


def load_json(path, default=None):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return default


def touch(path):
    try:
        os.utime(path, None)
    except OSError:
        try:
            open(path, "a").close()
        except OSError:
            pass


def ledger_summary():
    d = load_json(os.path.join(DATA, "send_ledger.json"), {})
    if not isinstance(d, dict) or not d:
        return "ledger: none"
    items = sorted(d.values(), key=lambda x: x.get("at", 0))[-3:]
    now = time.time()
    parts = []
    for i in items:
        ago = max(0, int((now - i.get("at", now)) / 60))
        parts.append(f"{i.get('kind', '?')}/{i.get('status', '?')}/{ago}m ago")
    return "ledger last3: " + ", ".join(parts)


def fire_typing(owner_id):
    if os.environ.get("ILINK_FAST_NO_TYPING") == "1" or not owner_id:
        return
    env = dict(os.environ, ILINK_DATA_DIR=DATA)
    try:
        subprocess.Popen(
            [PY, ILINK, "typing", owner_id, "start"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env,
        )
    except Exception:
        pass


def claim():
    if os.path.exists(os.path.join(DATA, "KILL_SWITCH")):
        print("KILL_SWITCH")
        return 3
    resumed = False
    if os.path.exists(PROCESSING):
        age = time.time() - os.path.getmtime(PROCESSING)
        if age < STALE_PROCESSING_SECS:
            print("BUSY processing in progress")
            return 0
        resumed = True  # stale: previous worker died, take over
    elif os.path.exists(PENDING):
        try:
            os.rename(PENDING, PROCESSING)  # atomic claim; loser gets ENOENT
        except OSError:
            print("BUSY claim race lost")
            return 0
    else:
        print("EMPTY")
        print(brief_status())
        return 0
    touch(PROCESSING)
    touch(CLAIM)
    batch = load_json(PROCESSING, {})
    msgs = batch.get("msgs", []) if isinstance(batch, dict) else []
    owner = (load_json(os.path.join(DATA, "owner.json"), {}) or {}).get("owner_id")
    kept, dropped = [], 0
    for m in msgs:
        if owner and m.get("from_user_id") not in (None, owner):
            dropped += 1
            continue
        kept.append({k: v for k, v in m.items()
                     if k not in ("context_token", "from_user_id")})
    fire_typing(owner)
    print("RESUMED" if resumed else "CLAIMED", f"msgs={len(kept)} dropped_non_owner={dropped}")
    print(brief_status())
    print(ledger_summary())
    print(json.dumps(kept, ensure_ascii=False))
    return 0


def reply(argv):
    key = None
    proactive = False
    i = 0
    while i < len(argv):
        if argv[i] == "--key" and i + 1 < len(argv):
            key = argv[i + 1]
            i += 2
        elif argv[i] == "--proactive":
            proactive = True
            i += 1
        else:
            i += 1
    text = sys.stdin.read().strip()
    if not key or not text:
        print("FAIL need --key and stdin text")
        return 2
    if os.path.exists(os.path.join(DATA, "KILL_SWITCH")):
        print("KILL_SWITCH")
        return 3
    batch = load_json(PROCESSING, {})
    msgs = batch.get("msgs", []) if isinstance(batch, dict) else []
    owner = (load_json(os.path.join(DATA, "owner.json"), {}) or {}).get("owner_id")
    token = next((m.get("context_token") for m in msgs if m.get("context_token")), None)
    if not owner or (not proactive and not token):
        print("FAIL no owner/token in processing batch")
        return 2
    if os.environ.get("ILINK_FAST_DRY") == "1":
        print(f"DRY would send {len(text)} chars proactive={proactive}")
        print("NEW_PENDING=" + ("1" if os.path.exists(PENDING) else "0"))
        return 0
    cmd = [PY, ILINK, "proactive", owner, text, "--key", key] if proactive else \
          [PY, ILINK, "send", owner, token, text, "--key", key]
    env = dict(os.environ, ILINK_DATA_DIR=DATA)
    r = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=60)
    if r.returncode != 0:
        print("FAIL send rc=", r.returncode, (r.stderr or r.stdout)[-300:])
        return 1
    try:
        os.remove(PROCESSING)
    except OSError:
        pass
    print("SENT")
    print("NEW_PENDING=" + ("1" if os.path.exists(PENDING) else "0"))
    return 0


if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "claim":
        sys.exit(claim())
    if cmd == "reply":
        sys.exit(reply(sys.argv[2:]))
    if cmd == "brief-status":
        print(brief_status())
        sys.exit(0)
    print("usage: ilink-fast-pilot.py claim|reply --key K [--proactive]|brief-status")
    sys.exit(2)
