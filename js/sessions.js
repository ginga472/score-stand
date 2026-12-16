// Sessions screen (iPad app only): practice recordings saved in the app's Documents/Sessions folder.
// The app sends the list through native.js; sharing and deleting go back to the app.
import { el, fill, toast } from './ui.js';
import * as native from './native.js';

const clock = (ms) => {
  const s = Math.round(ms / 1000);
  return s >= 3600 ? `${Math.floor(s / 3600)}:${String(Math.floor(s / 60) % 60).padStart(2, '0')}:${String(s % 60).padStart(2, '0')}` : `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`;
};
const minutes = (ms) => {
  const m = Math.round(ms / 60000);
  return m >= 60 ? `${Math.floor(m / 60)}h ${m % 60}m` : `${m} min`;
};
const when = (ms) => {
  const d = new Date(ms);
  const time = d.toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' });
  const today = new Date();
  const yesterday = new Date(today.getFullYear(), today.getMonth(), today.getDate() - 1);
  if (d.toDateString() === today.toDateString()) return `Today, ${time}`;
  if (d.toDateString() === yesterday.toDateString()) return `Yesterday, ${time}`;
  return `${d.toLocaleDateString(undefined, { weekday: 'short', month: 'short', day: 'numeric' })}, ${time}`;
};

// Totals for the last 7 days.
function week(sessions) {
  const since = Date.now() - 7 * 864e5;
  const recent = sessions.filter((x) => x.started >= since);
  const byPiece = new Map();
  for (const x of recent) for (const p of x.pieces || []) byPiece.set(p, (byPiece.get(p) || 0) + 1);
  const top = [...byPiece].sort((a, b) => b[1] - a[1])[0];
  return [
    ['Last 7 days', `${recent.length} session${recent.length === 1 ? '' : 's'}`],
    ['Playing time', minutes(recent.reduce((t, x) => t + x.playingMs, 0))],
    ['Chord Sprint', `${recent.reduce((t, x) => t + (x.sprintRounds || 0), 0)} rounds`],
    ['With notes', `${recent.filter((x) => x.review).length} of ${recent.length}`],
    ['Most practiced', top ? top[0] : '–', 'small'],
  ];
}

// One bar per session: amber where you played, sunset where it was Chord Sprint.
function timeline(x) {
  const pct = (f) => `${(f * 100).toFixed(1)}%`;
  const bar = (cls) => ([a, b]) => el('i', { class: cls, style: { left: pct(a), width: pct(Math.max(0.004, b - a)) } });
  return el('div', { class: 'timeline', title: 'When you were playing' },
    (x.paused || []).map(bar('paused')), (x.playing || []).map(bar(null)), (x.sprint || []).map(bar('sprint')));
}

// Notes on a session (from a teacher, Claude, or yourself) arrive as a fenced block:
//   ```woodshed
//   {"woodshed": 1, "session": "session-….json", "by": "optional author", "headline": "…",
//    "breakdown": [{"label": "…", "min": 6}], "findings": ["…"], "next": ["…"],
//    "plan": {"note": "optional", "blocks": [{"label": "Bars 15–18 hands together", "score": "Sonatina Op. 55 No. 1",
//             "page": 1, "bars": "15–18", "min": 10, "metronome": {"on": true, "bpm": 30}, "goal": "Slow enough that every note is right",
//             "boxes": [[1, 0.78, 0.43, 0.15, 0.10], [1, 0.07, 0.57, 0.51, 0.10]],
//             "tags": [[16, 1, 0.07, 0.57]]}]}}
// tags (optional) label only the bars the block's text names by number; leave it out otherwise.
// metronome: every block says whether the click is on, {"on": true, "bpm": 45}, or off, {"on": false}.
// Older notes with only "bpm": 45 still mean on at 45, and a block with neither means off.
//   ```
// plan is optional: a suggestion for the next session, shown on the Music screen (js/plan.js).
// A Chord Sprint block ({"score": "Chord Sprint", ...}) can add "keys": ["G"]; Start then switches Chord Sprint to those keys.
// Copy the message (or just the block) and tap "Paste notes". Synced notes arrive the same way.
export function parseNotes(text) {
  const fenced = /```\s*woodshed\s*\n([\s\S]*?)```/.exec(text);
  const raw = fenced ? fenced[1] : text.slice(text.indexOf('{'), text.lastIndexOf('}') + 1);
  let n;
  try { n = JSON.parse(raw); } catch { return null; }
  if (!n || n.woodshed !== 1 || typeof n.session !== 'string') return null;
  const strs = (a) => (Array.isArray(a) ? a.filter((x) => typeof x === 'string').map((x) => x.slice(0, 400)).slice(0, 12) : []);
  return {
    woodshed: 1,
    session: n.session,
    by: typeof n.by === 'string' ? n.by.trim().slice(0, 40) : '',
    headline: typeof n.headline === 'string' ? n.headline.slice(0, 300) : '',
    breakdown: (Array.isArray(n.breakdown) ? n.breakdown : [])
      .filter((b) => b && typeof b.label === 'string' && Number.isFinite(b.min) && b.min >= 0)
      .map((b) => ({ label: b.label.slice(0, 120), min: Math.round(b.min * 10) / 10 })).slice(0, 12),
    findings: strs(n.findings),
    next: strs(n.next),
    plan: parsePlan(n.plan),
  };
}

// Where the block's bars are, from scripts/score_bars.py: [page, x, y, w, h] as fractions of the page.
export function parseBoxes(a) {
  if (!Array.isArray(a)) return [];
  const frac = (v) => Number.isFinite(v) && v >= 0 && v <= 1;
  return a.filter((r) => Array.isArray(r) && r.length === 5 && Number.isInteger(r[0]) && r[0] >= 1 && r[0] <= 999
    && r.slice(1).every(frac) && r[3] > 0.01 && r[4] > 0.01).slice(0, 6).map((r) => r.map((v, i) => (i ? Math.round(v * 1e4) / 1e4 : v)));
}

// Number tags for bars a block names by number ("turn in bar 30's rests"), from scripts/score_bars.py tags:
// [bar, page, x, y], x/y = the bar's top-left corner as page fractions. Blocks that name no bar have none.
export function parseTags(a) {
  if (!Array.isArray(a)) return [];
  const frac = (v) => Number.isFinite(v) && v >= 0 && v <= 1;
  const int = (v, hi) => Number.isInteger(v) && v >= 1 && v <= hi;
  return a.filter((r) => Array.isArray(r) && r.length === 4 && int(r[0], 9999) && int(r[1], 999) && frac(r[2]) && frac(r[3]))
    .slice(0, 8).map((r) => [r[0], r[1], Math.round(r[2] * 1e4) / 1e4, Math.round(r[3] * 1e4) / 1e4]);
}

const MAX_BLOCKS = 8;
// Chord Sprint keys a plan block can ask for (same names as the Keys chips; Bb/Eb also accepted).
const SPRINT_KEYS = ['C', 'G', 'F', 'D', 'A', 'E', 'B♭', 'E♭'];
function parseKeys(k) {
  if (!Array.isArray(k)) return [];
  const names = k.filter((x) => typeof x === 'string').map((x) => x.trim().replace(/^([A-G])b$/, '$1♭'));
  return [...new Set(names.filter((x) => SPRINT_KEYS.includes(x)))];
}
// A block's metronome: {on: true, bpm} or {on: false}. The old flat "bpm" still counts as on.
export function parseMetronome(b) {
  const bpm = (x) => (Number.isFinite(x) && x >= 20 && x <= 240 ? Math.round(x) : null);
  const m = b.metronome;
  if (m === false || m === 'off') return { on: false, bpm: null };
  if (m && typeof m === 'object') {
    const t = bpm(m.bpm);
    return m.on !== false && t ? { on: true, bpm: t } : { on: false, bpm: null };
  }
  const t = bpm(b.bpm);
  return t ? { on: true, bpm: t } : { on: false, bpm: null };
}

// Up to 8 blocks (a full ~35-min session is often 5-6). Only the label is required; minutes default to 10.
function parsePlan(p) {
  if (!p || typeof p !== 'object' || !Array.isArray(p.blocks)) return null;
  const str = (x, max) => (typeof x === 'string' ? x.trim().slice(0, max) : '');
  const num = (x, lo, hi) => (Number.isFinite(x) && x >= lo && x <= hi ? Math.round(x) : null);
  const blocks = p.blocks.filter((b) => b && str(b.label, 120)).slice(0, MAX_BLOCKS).map((b) => ({
    label: str(b.label, 120),
    score: str(b.score, 120),
    page: num(b.page, 1, 999),
    bars: str(b.bars, 40),
    min: num(b.min, 1, 30) || 10,
    metronome: parseMetronome(b),
    goal: str(b.goal, 200),
    boxes: parseBoxes(b.boxes),
    tags: parseTags(b.tags),
    keys: parseKeys(b.keys),
  }));
  return blocks.length ? { note: str(p.note, 200), blocks } : null;
}

// Notes pass through parseNotes again on display, whoever wrote them (pasted or synced).
const readNotes = (x) => (x.review ? parseNotes(x.review) : null);

function review(x, open, toggle) {
  const n = readNotes(x);
  if (!n) return null;
  const total = n.breakdown.reduce((t, b) => t + b.min, 0) || 1;
  const list = (title, items, cls) => (items.length ? el('div', { class: 'review-col' },
    el('h4', { text: title }), el(cls === 'ol' ? 'ol' : 'ul', {}, items.map((t) => el('li', { text: t })))) : null);
  return el('div', { class: 'review' + (open ? ' open' : '') },
    el('button', { class: 'review-head', onclick: toggle },
      el('span', { class: 'review-badge', text: 'Notes' }),
      el('span', { class: 'review-text' },
        el('span', { class: 'review-headline', text: n.headline || 'Session notes' }),
        open && n.by ? el('span', { class: 'review-by muted', text: `From ${n.by}` }) : null),
      el('span', { class: 'muted', text: open ? 'Hide' : 'Show' })),
    open ? el('div', { class: 'review-body' },
      n.breakdown.length ? el('div', { class: 'review-col breakdown' },
        el('h4', { text: 'Where the time went' }),
        n.breakdown.map((b) => el('div', { class: 'brow' },
          el('span', { text: b.label }),
          el('div', { class: 'bbar' }, el('i', { style: { width: `${(100 * b.min) / total}%` } })),
          el('b', { text: `${b.min} min` })))) : null,
      list('What stood out', n.findings),
      list('Next session', n.next, 'ol')) : null);
}

export function renderSessions(root, go) {
  const app = native.appBar(el, 'sessions', go);
  const summary = el('div', { class: 'week' });
  const list = el('ul', { class: 'session-list' });
  let delArm = null;
  let mergeArm = null;
  let tick;
  const opened = new Set();

  window.pastedText = (text) => {
    const n = parseNotes(text || '');
    if (!n) { toast("The clipboard doesn't have session notes. Copy the whole message, or the woodshed block in it."); return; }
    // Notes for a recording that has been merged go on the recording it was merged into.
    const target = native.sessionFor(n.session);
    if (!target) { toast(`No session called ${n.session} on this iPad.`); return; }
    opened.add(target);
    native.saveNotes(target, JSON.stringify({ ...n, session: target }));
  };
  window.sessionsMerged = (name) => toast(name ? "Merged into one session. The day's notes came along." : "Couldn't merge those sessions.");
  window.notesSaved = (ok) => toast(ok ? 'Notes added to the session.' : "Couldn't save those notes.");

  function draw() {
    clearInterval(tick);
    const st = native.recording();
    fill(summary, week(st.sessions).map(([k, v, cls]) => el('div', {}, el('span', { text: k }), el('b', { class: cls, text: v }))));
    summary.hidden = !st.sessions.length;
    const live = st.recording ? el('li', { class: 'session live' },
      el('div', { class: 'session-meta' },
        el('strong', {}, el('span', { class: 'rec-dot' + (st.paused ? ' paused' : '') }), st.paused ? ' Paused' : ' Recording now'),
        el('span', { class: 'muted rec-clock' })),
      el('span', { class: 'muted', text: st.paused ? "Nothing is being saved until you resume." : 'Every note is being saved, on every screen.' }),
      el('span', { class: 'muted', text: st.paused ? 'Tap the grey bar to resume' : 'Tap the red bar to pause or stop' })) : null;
    if (live) {
      const upd = () => { live.querySelector('.rec-clock').textContent = clock(native.activeMs()); };
      upd();
      tick = setInterval(upd, 1000);
    }
    // A day split into several recordings (Stop & save between plan blocks) can be joined back
    // into one. Offered once per day, on that day's newest recording.
    const day = (x) => new Date(x.started).toDateString();
    const sameDay = (x) => st.sessions.filter((y) => y.complete && day(y) === day(x));
    const offerMerge = (x, i) => x.complete && (i === 0 || day(st.sessions[i - 1]) !== day(x) || !st.sessions[i - 1].complete) && sameDay(x).length > 1;
    fill(list, live, st.sessions.map((x, i) => {
      const what = [...(x.pieces || [])];
      if (x.sprintRounds) what.push(`Chord Sprint × ${x.sprintRounds}`);
      const toggle = () => { if (opened.has(x.name)) opened.delete(x.name); else opened.add(x.name); draw(); };
      return el('li', { class: 'session' },
        el('div', { class: 'session-meta' },
          el('strong', { text: when(x.started) }),
          el('span', { class: 'muted', text: `${minutes(x.durationMs - (x.pausedMs || 0))} · ${minutes(x.playingMs)} playing · ${x.notes} notes${x.pausedMs >= 60000 ? ` · ${minutes(x.pausedMs)} paused` : ''}` })),
        el('div', {},
          timeline(x),
          what.length ? el('div', { class: 'tags' }, what.map((t) => el('span', { class: 'tag', text: t }))) : null),
        el('div', { class: 'row' },
          el('button', { onclick: () => native.shareSession(x.name) }, 'Share'),
          el('button', { class: 'ghost' + (delArm === x.name ? ' warn' : ''), onclick: () => {
            if (delArm === x.name) { delArm = null; native.deleteSession(x.name); } else { delArm = x.name; draw(); }
          } }, delArm === x.name ? 'Tap to confirm' : 'Delete'),
          offerMerge(x, i) ? el('button', { class: 'ghost' + (mergeArm === x.name ? ' warn' : ''), onclick: () => {
            if (mergeArm === x.name) { mergeArm = null; native.mergeSessions(sameDay(x).map((y) => y.name)); } else { mergeArm = x.name; delArm = null; draw(); }
          } }, mergeArm === x.name ? `Tap to merge ${sameDay(x).length} into one` : `Merge this day's ${sameDay(x).length} recordings`) : null),
        review(x, opened.has(x.name), toggle));
    }));
    empty.hidden = !!(st.sessions.length || st.recording);
  }

  const empty = el('div', { class: 'empty' },
    el('p', { text: 'No sessions yet.' }),
    el('p', { class: 'muted', text: 'Tap Record before you practice. Every note you play is saved, on any screen, until you stop or go 20 minutes without playing. Tap the red bar to pause if something comes up.' }));

  fill(root, el('div', { class: 'library' },
    app.bar,
    el('div', { class: 'page-head' },
      el('div', {},
        el('h1', { text: 'Sessions' }),
        el('p', { class: 'sub', text: 'Your recordings, with notes from whoever reviewed them.' })),
      el('div', { class: 'head-actions' },
        el('div', { class: 'legend' }, el('span', {}, el('i'), 'Playing'), el('span', {}, el('i', { class: 'sprint' }), 'Chord Sprint'), el('span', {}, el('i', { class: 'paused' }), 'Paused')),
        el('button', { onclick: native.paste }, 'Paste notes'))),
    summary,
    empty,
    list));

  const off = native.onRecording(draw);
  draw();
  root._cleanup = () => { clearInterval(tick); off(); app.off(); window.pastedText = null; window.notesSaved = null; window.sessionsMerged = null; };
}
