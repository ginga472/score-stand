#!/usr/bin/env python3
"""Reviewer side of Woodshed session sync (used by Claude).

Signs in to Supabase as the reviewer account, which the database only lets read your
practice sessions and save notes on them (see supabase/sessions.sql). No admin key.
Needs WOODSHED_REVIEWER_EMAIL and WOODSHED_REVIEWER_PASSWORD in the environment.
  python3 -I woodshed_sessions.py list [N]               recent sessions, newest first
  python3 -I woodshed_sessions.py get NAME [OUT.json]     download one session file (--exact: don't follow a merge)
  python3 -I woodshed_sessions.py notes NAME NOTES.json   save notes (the woodshed block's JSON)
A recording merged into another on the iPad (Sessions > Merge) resolves to the merged one for
get and notes, and list marks it; the merged one only shows up as such after it has re-uploaded.
  python3 -I woodshed_sessions.py clicks FILE.json        metronome and plan-block summary of a downloaded session
Library (needs supabase/score-inbox.sql; pypdf for page counts):
  python3 -I woodshed_sessions.py scores                  list the score library
  python3 -I woodshed_sessions.py add-score FILE.pdf "Title" [tag ...]   upload a new score (tagged "from Claude")
  python3 -I woodshed_sessions.py edit-score ID [--title T] [--tags a,b]  rename or retag
  python3 -I woodshed_sessions.py remove-score ID         remove (soft delete, like the app) and delete its PDF
  python3 -I woodshed_sessions.py get-score ID [OUT.pdf]  download a score's PDF
Uses only the standard library; HTTPS_PROXY and SSL_CERT_FILE are honored.
"""
import json, os, re, ssl, sys, urllib.parse, urllib.request

# Public by design (same values as js/config.js): they identify the project, they grant nothing.
URL = os.environ.get("WOODSHED_SUPABASE_URL", "https://wmaofvonemfhqsyfesof.supabase.co")
KEY = os.environ.get("WOODSHED_SUPABASE_KEY", "sb_publishable_e17Lps_hlM_JxYHQ5GXmJw_fC6tQUQC")
NAME = re.compile(r"^session-\d{4}-\d{2}-\d{2}-\d{6}\.json$")
CTX = ssl.create_default_context(cafile=os.environ.get("SSL_CERT_FILE") or None)
_token = None


def http(method, path, body=None, auth=True, raw=False):
    headers = {"apikey": KEY, "Content-Type": "application/json"}
    if auth:
        headers["Authorization"] = f"Bearer {token()}"
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(URL + path, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, context=CTX, timeout=60) as r:
            text = r.read().decode()
    except urllib.error.HTTPError as e:
        sys.exit(f"{e.code}: {e.read().decode()[:300]}")
    return text if raw else json.loads(text or "null")


def token():
    global _token
    if not _token:
        email, pw = os.environ.get("WOODSHED_REVIEWER_EMAIL"), os.environ.get("WOODSHED_REVIEWER_PASSWORD")
        if not email or not pw:
            sys.exit("WOODSHED_REVIEWER_EMAIL and WOODSHED_REVIEWER_PASSWORD aren't set in this environment.")
        _token = http("POST", "/auth/v1/token?grant_type=password", {"email": email, "password": pw}, auth=False)["access_token"]
    return _token


def merged_into(name, rows):
    """The recording `name` was merged into, or None. Merging (Sessions screen) joins a day's
    recordings into its first one and deletes the rest on the iPad; their old rows stay here. Once the
    merged one has uploaded again, it starts earlier and runs past the later ones' start."""
    me = next((r for r in rows if r["name"] == name), None)
    if not me:
        return None
    t = lambda r: __import__("datetime").datetime.fromisoformat(r["started_at"].replace("Z", "+00:00")).timestamp() * 1000
    for r in sorted(rows, key=t):
        if r["name"] != name and r["name"][8:18] == name[8:18] and t(r) < t(me) < t(r) + r["duration_ms"]:
            return r["name"]
    return None


def day_rows(name):
    day = name[8:18]  # session-YYYY-MM-DD-...
    return http("GET", "/rest/v1/practice_sessions?select=owner,name,started_at,duration_ms"
                       f"&name=like.{urllib.parse.quote('session-' + day + '-*')}")


def row(name, follow=True):
    """A session's row. A recording that was merged into another resolves to the merged one, since
    that's the one still on the iPad (notes saved on the old name used to be lost)."""
    if not NAME.match(name):
        sys.exit(f"not a session file name: {name}")
    rows = day_rows(name)
    if not any(r["name"] == name for r in rows):
        sys.exit(f"no session called {name}")
    target = merged_into(name, rows) if follow else None
    if target:
        print(f"{name} was merged into {target}; using {target}", file=sys.stderr)
        name = target
    return next(r for r in rows if r["name"] == name)


def clean(n, name):
    """Same shape and limits as the app's parseNotes."""
    s = lambda x, m: x[:m] if isinstance(x, str) else ""
    strs = lambda a: [x[:400] for x in a if isinstance(x, str)][:12] if isinstance(a, list) else []
    bd = [b for b in (n.get("breakdown") or []) if isinstance(b, dict) and isinstance(b.get("label"), str)
          and isinstance(b.get("min"), (int, float)) and b["min"] >= 0]
    return {"woodshed": 1, "session": name, "by": s(n.get("by", "Claude"), 40).strip(),
            "headline": s(n.get("headline"), 300),
            "breakdown": [{"label": b["label"][:120], "min": round(b["min"], 1)} for b in bd][:12],
            "findings": strs(n.get("findings")), "next": strs(n.get("next")), **plan(n.get("plan"))}


def boxes(a):
    """[page, x, y, w, h] fractions from scripts/score_bars.py box; same checks as parseBoxes."""
    ok = lambda v: isinstance(v, (int, float)) and not isinstance(v, bool) and 0 <= v <= 1
    rows = [r for r in a if isinstance(r, list) and len(r) == 5 and isinstance(r[0], int) and 1 <= r[0] <= 999
            and all(ok(v) for v in r[1:]) and r[3] > 0.01 and r[4] > 0.01] if isinstance(a, list) else []
    return [[r[0]] + [round(v, 4) for v in r[1:]] for r in rows][:6]


def tags(a):
    """[bar, page, x, y] from scripts/score_bars.py tags; same checks as parseTags. Only for bars the block names."""
    ok = lambda v: isinstance(v, (int, float)) and not isinstance(v, bool) and 0 <= v <= 1
    whole = lambda v, hi: isinstance(v, int) and not isinstance(v, bool) and 1 <= v <= hi
    rows = [r for r in a if isinstance(r, list) and len(r) == 4 and whole(r[0], 9999) and whole(r[1], 999)
            and ok(r[2]) and ok(r[3])] if isinstance(a, list) else []
    return [[r[0], r[1], round(r[2], 4), round(r[3], 4)] for r in rows][:8]


MAX_BLOCKS = 8  # same as js/sessions.js


SPRINT_KEYS = ["C", "G", "F", "D", "A", "E", "B♭", "E♭"]  # same as parseKeys in js/sessions.js


def sprint_keys(k):
    """Chord Sprint keys for a plan block, e.g. ["G"] (Bb/Eb accepted)."""
    if not isinstance(k, list):
        return []
    names = [x.strip()[0] + "♭" if len(x.strip()) == 2 and x.strip()[1] == "b" else x.strip() for x in k if isinstance(x, str) and x.strip()]
    return list(dict.fromkeys(n for n in names if n in SPRINT_KEYS))


def metronome(b, i):
    """A block's click, same as parseMetronome in js/sessions.js: {"on": True, "bpm": 45} or {"on": False}.
    Every new block must say which, so the app can show it; a block with neither is refused rather
    than guessed. Old notes with a flat "bpm" still read as on."""
    m = b.get("metronome")
    ok = lambda x: isinstance(x, (int, float)) and not isinstance(x, bool) and 20 <= x <= 240
    if m is False or m == "off":
        return {"on": False}
    if isinstance(m, dict):
        if m.get("on") is False:
            return {"on": False}
        if m.get("on") is True and ok(m.get("bpm")):
            return {"on": True, "bpm": round(m["bpm"])}
        sys.exit(f'plan block {i + 1} ("{b.get("label")}"): metronome must be {{"on": true, "bpm": 20-240}} or {{"on": false}}, got {json.dumps(m)}')
    if ok(b.get("bpm")):
        return {"on": True, "bpm": round(b["bpm"])}
    sys.exit(f'plan block {i + 1} ("{b.get("label")}") has no metronome: add {{"on": true, "bpm": N}} or {{"on": false}}')


def plan(p):
    """Optional next-session plan, same limits as parsePlan in js/sessions.js."""
    if not isinstance(p, dict) or not isinstance(p.get("blocks"), list):
        return {}
    s = lambda x, m: x.strip()[:m] if isinstance(x, str) else ""
    num = lambda x, lo, hi: round(x) if isinstance(x, (int, float)) and not isinstance(x, bool) and lo <= x <= hi else None
    blocks = [{"label": s(b["label"], 120), "score": s(b.get("score"), 120), "page": num(b.get("page"), 1, 999),
               "bars": s(b.get("bars"), 40), "min": num(b.get("min"), 1, 30) or 10, "metronome": metronome(b, i),
               "goal": s(b.get("goal"), 200), "boxes": boxes(b.get("boxes")), "tags": tags(b.get("tags")), "keys": sprint_keys(b.get("keys"))}
              for i, b in enumerate(x for x in p["blocks"] if isinstance(x, dict) and s(x.get("label"), 120))]
    if len(blocks) > MAX_BLOCKS:
        sys.exit(f"plan has {len(blocks)} blocks; the app shows at most {MAX_BLOCKS}. Trim it rather than lose blocks silently.")
    return {"plan": {"note": s(p.get("note"), 200), "blocks": blocks}} if blocks else {}


def clicks(path, tol=60):
    """How closely the playing followed the built-in metronome, plus the plan blocks that were started
    and any pauses (Alan paused recording; that time isn't practice or idle).
    Note onsets (chords grouped within 60 ms) are compared with the eighth-note grid of the clicks as
    heard (downbeatMs + latencyMs). "with click" = within ±tol ms; chance = what random playing would get."""
    import statistics as st
    d = json.load(open(path))
    marks = sorted(d.get("markers", []), key=lambda m: m.get("ms", 0))
    end = d.get("durationMs", 0)
    onsets = []
    for e in d.get("events", []):
        if e[1] & 0xF0 == 0x90 and e[3] > 0 and (not onsets or e[0] - onsets[-1] > 60):
            onsets.append(e[0])
    clock = lambda ms: f"{ms // 60000}:{ms // 1000 % 60:02d}"
    runs = [m for m in marks if m.get("k") == "metronome"]
    if not runs:
        print("metronome: not used")
    for i, m in enumerate(runs):
        if not m.get("on"):
            continue
        stop = next((r["ms"] for r in runs[i + 1:]), end)
        bpm, lat = m["bpm"], m.get("latencyMs", 0)
        period = 60000 / bpm / 2
        heard = m["downbeatMs"] + lat
        on = [t for t in onsets if m["ms"] <= t < stop]
        off = lambda t: (t - heard + period / 2) % period - period / 2  # signed: negative = ahead of the click
        chance = min(1, 2 * tol / period)
        print(f"metronome {clock(m['ms'])}-{clock(stop)} at {bpm} bpm (accent {m.get('beats')}, clicks/beat {m.get('sub')}), "
              f"{len(on)} onsets, chance {chance:.0%}")
        if not on:
            continue
        offs = [off(t) for t in on]
        print(f"  overall: {sum(abs(o) <= tol for o in offs) / len(offs):.0%} with click, median {st.median(offs):+.0f} ms")
        w = 20000
        for a in range(m["ms"], stop, w):
            win = [off(t) for t in on if a <= t < a + w]
            if len(win) >= 4:
                print(f"  {clock(a)}  {len(win):3} onsets  {sum(abs(o) <= tol for o in win) / len(win):4.0%} with click  "
                      f"median {st.median(win):+5.0f} ms")
    for m in marks:
        k = m.get("k", "")
        if k in ("pause", "resume"):
            print(f"{k} {clock(m['ms'])}")
        if k.startswith("plan_"):
            extra = {x: m[x] for x in ("label", "bars", "min", "bpm", "reason", "playedMin") if x in m}
            print(f"{k} {clock(m['ms'])} {m.get('id', '')} {json.dumps(extra, ensure_ascii=False)}")


def pages(path):
    try:
        from pypdf import PdfReader
    except ImportError:
        sys.exit("pip install pypdf (used to count pages)")
    return len(PdfReader(path).pages)


def owner_id():
    rows = http("GET", "/rest/v1/practice_sessions?select=owner&limit=1")
    if not rows:
        sys.exit("can't find the owner account (no readable sessions)")
    return rows[0]["owner"]


def now_ms():
    import time
    return int(time.time() * 1000)


def score(sid):
    rows = http("GET", f"/rest/v1/scores?select=*&id=eq.{urllib.parse.quote(sid)}&deleted=is.false")
    if not rows:
        sys.exit(f"no score with id {sid}")
    return rows[0]


def storage(method, path, data=None, ctype="application/pdf"):
    headers = {"apikey": KEY, "Authorization": f"Bearer {token()}"}
    if data is not None:
        headers["Content-Type"] = ctype
    req = urllib.request.Request(f"{URL}/storage/v1/object/{path}", data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, context=CTX, timeout=120) as r:
            return r.read()
    except urllib.error.HTTPError as e:
        sys.exit(f"storage {method} refused {e.code}: {e.read().decode()[:300]}")


def add_score(path, title, tags):
    import uuid
    with open(path, "rb") as f:
        data = f.read()
    if not data.startswith(b"%PDF-") or len(data) > 80 * 1024 * 1024:
        sys.exit("not a PDF, or over 80 MB")
    n, sid, owner = pages(path), str(uuid.uuid4()), owner_id()
    storage("POST", f"scores/{owner}/{sid}.pdf", data)
    tags = list(dict.fromkeys([t[:40] for t in tags if t] + ["from Claude"]))[:8]
    http("POST", "/rest/v1/scores", {"id": sid, "owner": owner, "title": title[:200], "tags": tags, "page_count": n,
                                     "last_page": 1, "updated_ms": now_ms(), "deleted": False})
    print(f"added '{title}' ({n} pages, id {sid})")


def edit_score(sid, args):
    s, patch = score(sid), {}
    while args:
        k, v, args = args[0], args[1] if len(args) > 1 else "", args[2:]
        if k == "--title" and v:
            patch["title"] = v[:200]
        elif k == "--tags":
            patch["tags"] = [t.strip()[:40] for t in v.split(",") if t.strip()][:8]
        else:
            sys.exit(__doc__)
    if not patch:
        sys.exit("nothing to change")
    patch["updated_ms"] = now_ms()
    http("PATCH", f"/rest/v1/scores?id=eq.{s['id']}", patch)
    print(f"updated '{patch.get('title', s['title'])}'")


def remove_score(sid):
    s = score(sid)
    http("PATCH", f"/rest/v1/scores?id=eq.{s['id']}", {"deleted": True, "updated_ms": now_ms()})
    storage("DELETE", f"scores/{s['owner']}/{s['id']}.pdf")
    print(f"removed '{s['title']}'")


def main(argv):
    if not argv:
        sys.exit(__doc__)
    cmd = argv[0]
    if cmd == "list":
        limit = max(1, min(int(argv[1]) if len(argv) > 1 else 20, 100))
        rows = http("GET", "/rest/v1/practice_sessions?select=name,started_at,duration_ms,playing_ms,note_count,pieces,"
                           f"sprint_rounds,review_at&order=started_at.desc&limit={limit}")
        mins = lambda ms: f"{round(ms / 60000)} min"
        for s in rows:
            into = merged_into(s["name"], rows)
            print(f"{s['name']}  {s['started_at'][:16]}  {mins(s['duration_ms'])} long, {mins(s['playing_ms'])} playing"
                  f"  {', '.join(s['pieces']) or '-'}  sprint×{s['sprint_rounds']}  {'has notes' if s['review_at'] else 'no notes'}"
                  + (f"  [merged into {into}: review that one]" if into else ""))
    elif cmd == "get" and len(argv) >= 2:
        exact = "--exact" in argv
        argv = [a for a in argv if a != "--exact"]
        r = row(argv[1], follow=not exact)
        text = http("GET", f"/storage/v1/object/authenticated/sessions/{r['owner']}/{r['name']}", raw=True)
        out = argv[2] if len(argv) > 2 else r["name"]
        with open(out, "w") as f:
            f.write(text)
        print(f"saved {out}")
    elif cmd == "notes" and len(argv) == 3:
        r = row(argv[1])
        with open(argv[2]) as f:
            notes = clean(json.load(f), r["name"])
        ok = http("POST", "/rest/v1/rpc/save_session_notes", {"p_name": r["name"], "p_notes": notes})
        print("saved" if ok else "not saved (no access to that session)")
    elif cmd == "add-score" and len(argv) >= 3:
        add_score(argv[1], argv[2], argv[3:])
    elif cmd == "scores":
        for r in http("GET", "/rest/v1/scores?select=id,title,tags,page_count,added_at&deleted=is.false&order=title"):
            print(f"{r['id']}  {r['added_at'][:10]}  {r['page_count']:3} pp  {r['title']}  [{', '.join(r['tags'])}]")
    elif cmd == "edit-score" and len(argv) >= 3:
        edit_score(argv[1], argv[2:])
    elif cmd == "remove-score" and len(argv) == 2:
        remove_score(argv[1])
    elif cmd == "get-score" and len(argv) >= 2:
        s = score(argv[1])
        out = argv[2] if len(argv) > 2 else re.sub(r"[^a-z0-9]+", "-", s["title"].lower()).strip("-") + ".pdf"
        with open(out, "wb") as f:
            f.write(storage("GET", f"authenticated/scores/{s['owner']}/{s['id']}.pdf"))
        print(f"saved {out}")
    elif cmd == "clicks" and len(argv) == 2:
        clicks(argv[1])
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
