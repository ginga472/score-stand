// "Plan for today" on the Music screen (iPad app only): a few short blocks suggested in the notes of
// your latest reviewed session. A suggestion, not a script: start any block in any order, stretch it,
// skip it, or fold the whole card away. Starting a block opens the score at its page, sets the
// metronome to its tempo (or turns it off if the block has none), and runs a soft timer that chimes when the time is up.
import * as db from './db.js';
import { el, fill, toast } from './ui.js';
import * as native from './native.js';
import { parseNotes } from './sessions.js';

const MAX_AGE = 5 * 864e5;  // older plans are stale

// The newest session whose notes carry a plan.
function latestPlan() {
  for (const x of native.recording().sessions) {
    if (Date.now() - x.started > MAX_AGE) return null;
    const n = x.review ? parseNotes(x.review) : null;
    if (n?.plan) return { session: x.name, mergedFrom: x.mergedFrom || [], started: x.started, by: n.by, ...n.plan };
  }
  return null;
}

const blockId = (plan, i) => `${plan.session}#${i}`;

async function progress(plan) {
  const p = await db.getMeta('plan');
  if (p && p.session === plan.session) return p;
  // Blocks already ticked off stay ticked when the plan's recording is merged into an earlier one.
  if (p && plan.mergedFrom.includes(p.session)) {
    const moved = { ...p, session: plan.session };
    await db.setMeta('plan', moved);
    return moved;
  }
  return { session: plan.session, done: [], folded: false };
}

// Ticks blocks off when you tap "Done" on the plan timer, from any screen.
export function trackPlan() {
  native.onPractice(async (_st, event) => {
    if (!event?.planEnded || event.reason !== 'done') return;
    const [session, i] = String(event.planEnded).split('#');
    await markDone(session, Number(i));
  });
  // "Next block" on the pill panel: the app ends the running block, then asks for the next one.
  window.planNext = async (prevId) => {
    const plan = latestPlan();
    if (!plan) return;
    const [session, i] = String(prevId || '').split('#');
    const from = session === plan.session ? Number(i) : -1;
    const prog = from >= 0 ? await markDone(plan.session, from) : await progress(plan);
    const next = nextIndex(plan, prog.done, from);
    if (next >= 0) await startBlock(plan, next, prog.done, (hash) => { location.hash = hash; });
  };
}

async function markDone(session, i) {
  const p = await db.getMeta('plan');
  const cur = p && p.session === session ? p : { session, done: [], folded: false };
  if (!cur.done.includes(i)) { cur.done.push(i); await db.setMeta('plan', cur); }
  return cur;
}

// The block to do after block `from`: the first one not done after it, else the first one not
// done before it. -1 when everything else is done.
function nextIndex(plan, done, from) {
  const open = (k) => k !== from && !done.includes(k);
  for (let k = from + 1; k < plan.blocks.length; k++) if (open(k)) return k;
  for (let k = 0; k < Math.min(from, plan.blocks.length); k++) if (open(k)) return k;
  return -1;
}

const blockMeta = (b) => [b.score, b.page ? `p.${b.page}` : '', b.bars ? `bars ${b.bars}` : '', `${b.min} min`]
  .filter(Boolean).join(' · ');
// The block's click as the app gets it: a tempo, or null for off.
const clickBpm = (b) => (b.metronome?.on ? b.metronome.bpm : null);

// A chip that says at a glance whether this block uses the metronome: amber "Click ♩ 45" when it clicks,
// a quiet dashed "No click" when it doesn't.
export function clickChip(bpm) {
  return bpm
    ? el('span', { class: 'click-chip on', title: `Metronome on at ${bpm} bpm`, text: `Click ♩ ${bpm}` })
    : el('span', { class: 'click-chip off', title: 'Metronome off for this block', text: 'No click' });
}

// Starts block i: the timer (and recording) in the app, then its score at its page, or Chord Sprint.
async function startBlock(plan, i, done, go) {
  const b = plan.blocks[i];
  const n = nextIndex(plan, done, i);
  const next = n >= 0 ? { label: plan.blocks[n].label, meta: blockMeta(plan.blocks[n]), bpm: clickBpm(plan.blocks[n]) } : null;
  native.startPlan({ id: blockId(plan, i), label: b.label, goal: b.goal, min: b.min, bpm: clickBpm(b), bars: b.bars,
    pos: i + 1, of: plan.blocks.length, next });
  if (/chord sprint/i.test(b.score)) { native.openChordSprint(b.keys); return; }
  const score = await findScore(b.score);
  native.openMusic();  // from Chord Sprint, come back to the music
  if (score) go(`#/score/${score.id}${b.page ? `/${b.page}` : ''}`);
  else if (b.score) toast(`Couldn't find "${b.score}" in your library. Open it yourself; the timer is running.`);
}

// Finds the score a block names: the exact title first (reviews copy it from the session), then the
// closest match by words, so "Sonatina Op. 55 No. 1" still finds "sonatina-op55-no1-kuhlau".
async function findScore(name) {
  if (!name) return null;
  const scores = await db.getAll('scores');
  const words = (t) => t.toLowerCase().replace(/([a-z])(\d)|(\d)([a-z])/g, '$1$3 $2$4').split(/[^a-z0-9]+/).filter(Boolean);
  const exact = scores.find((s) => s.title.toLowerCase() === name.toLowerCase());
  if (exact) return exact;
  const want = words(name);
  let best = null, bestScore = 0;
  for (const s of scores) {
    const have = new Set(words(s.title));
    const hit = want.filter((w) => have.has(w)).length / (want.length || 1);
    if (hit > bestScore) { best = s; bestScore = hit; }
  }
  return bestScore >= 0.6 ? best : null;
}

// The running block's bars on this page of this score, as [{i, x, y, w, h}] page fractions, with
// any box you moved by hand, plus number tags for the bars its goal names (tags: [{bar, x, y}]). Empty when no block is running or it's about another score or page.
export async function highlights(scoreId, page) {
  const running = native.practice().plan;
  const plan = running && latestPlan();
  if (!plan) return null;
  const i = plan.blocks.findIndex((_, k) => blockId(plan, k) === running.id);
  const b = plan.blocks[i];
  if (!b?.boxes?.length && !b?.tags?.length) return null;
  if ((await findScore(b.score))?.id !== scoreId) return null;
  const moved = (await db.getMeta('planBoxes')) || {};
  const rects = (moved.id === running.id && moved.boxes) || b.boxes;
  return {
    id: running.id, label: b.bars ? `Bars ${b.bars}` : b.label, goal: b.goal, all: rects,
    rects: rects.map((r, k) => ({ k, x: r[1], y: r[2], w: r[3], h: r[4], page: r[0] })).filter((r) => r.page === page),
    tags: (b.tags || []).filter((t) => t[1] === page).map((t) => ({ bar: t[0], x: t[2], y: t[3] })),
  };
}

// Saves a box you dragged, for this block only (the next plan starts fresh).
export async function moveBox(hl, k, rect) {
  const boxes = hl.all.map((r, j) => (j === k ? [r[0], rect.x, rect.y, rect.w, rect.h] : r));
  hl.all = boxes;
  await db.setMeta('planBoxes', { id: hl.id, boxes });
}

const day = (ms) => {
  const d = new Date(ms), today = new Date();
  if (d.toDateString() === today.toDateString()) return "today's";
  const y = new Date(today.getFullYear(), today.getMonth(), today.getDate() - 1);
  if (d.toDateString() === y.toDateString()) return "yesterday's";
  return `${d.toLocaleDateString(undefined, { weekday: 'long' })}'s`;
};

export function planCard(go) {
  const card = el('section', { class: 'plan', hidden: true });
  if (!native.inApp) return { node: card, off: () => {} };
  let tick = null;
  let seq = 0;

  async function draw() {
    const my = ++seq;
    clearInterval(tick);
    const plan = latestPlan();
    if (!plan) { card.hidden = true; return; }
    const prog = await progress(plan);
    if (my !== seq) return;
    const running = native.practice().plan;
    const save = async (changes) => { await db.setMeta('plan', { ...prog, ...changes }); draw(); };
    const left = plan.blocks.filter((_, i) => !prog.done.includes(i)).length;

    const head = el('div', { class: 'plan-head' },
      el('div', {},
        el('h2', { text: 'Plan for today' }),
        el('p', { class: 'muted', text: prog.folded
          ? `${left ? `${left} of ${plan.blocks.length} blocks to go` : 'All done'} · from ${day(plan.started)} session`
          : `Suggested after ${day(plan.started)} session${plan.by ? ` by ${plan.by}` : ''}. Pick any block, in any order, or skip it.` })),
      el('button', { class: 'ghost small', onclick: () => save({ folded: !prog.folded }) }, prog.folded ? 'Show' : 'Fold away'));

    if (prog.folded) { fill(card, head); card.hidden = false; card.classList.add('folded'); return; }
    card.classList.remove('folded');

    const rows = plan.blocks.map((b, i) => {
      const id = blockId(plan, i);
      const done = prog.done.includes(i);
      const live = running?.id === id;
      const meta = blockMeta(b);
      const clock = el('span', { class: 'plan-clock' });
      const start = () => startBlock(plan, i, prog.done, go);
      const hasNext = nextIndex(plan, prog.done, i) >= 0;
      const actions = live
        ? [clock,
          el('button', { class: (hasNext ? 'ghost' : 'primary') + ' small', onclick: () => native.endPlan('done') }, 'Done'),
          hasNext ? el('button', { class: 'primary small', onclick: () => native.nextPlan() }, 'Next →') : null]
        : done
          ? [el('span', { class: 'plan-done', text: '✓ Done' }), el('button', { class: 'ghost small', onclick: start }, 'Again')]
          : [el('button', { class: 'primary small', onclick: start }, 'Start')];
      if (live) {
        const upd = () => {
          const s = Math.max(0, Math.round((running.paused ? running.leftMs : running.endsMs - Date.now()) / 1000));
          clock.textContent = s ? `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')} left${running.paused ? ' · paused' : ''}` : "Time's up";
        };
        upd();
        tick = setInterval(upd, 1000);
      }
      return el('li', { class: 'plan-block' + (done ? ' done' : '') + (live ? ' live' : '') },
        el('span', { class: 'plan-num', text: String(i + 1) }),
        el('div', { class: 'plan-text' },
          el('strong', { text: b.label }),
          el('span', { class: 'plan-meta' }, clickChip(clickBpm(b)), el('span', { class: 'muted', text: meta })),
          b.goal ? el('span', { class: 'plan-goal', text: b.goal }) : null),
        el('div', { class: 'plan-actions' }, actions));
    });

    fill(card, head,
      plan.note ? el('p', { class: 'plan-note', text: plan.note }) : null,
      el('ol', { class: 'plan-list' }, rows),
      el('p', { class: 'muted plan-foot', text: '♩ = the block starts the click at that tempo; No click = it turns the click off. Tempos are a ceiling, not a target: slower is always fine. Starting a block records it, so the next review sees what you tried.' }));
    card.hidden = false;
  }

  const offRec = native.onRecording(draw);
  const offPrac = native.onPractice(() => setTimeout(draw, 50));  // after trackPlan has saved
  draw();
  return { node: card, off: () => { clearInterval(tick); offRec(); offPrac(); } };
}
