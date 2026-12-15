// Metronome panel and plan-block bridge, shared by the Music and Chord Sprint screens of the
// Woodshed iPad app. A plain script (not a module) so both pages can load it. The click itself
// runs in the app, which also writes it into the session recording; this page only shows controls.
// Outside the app (the Score Stand website) it does nothing.
(function () {
  'use strict';
  if (!window.__pianoApp) return;

  const post = (body) => {
    try { window.webkit.messageHandlers.practice.postMessage(body); } catch (e) { /* not in the app */ }
  };
  let state = { metronome: { on: false, bpm: 60, beats: 4, sub: 1, volume: 0.8 }, plan: null };
  const listeners = new Set();
  window.practiceState = (st) => {
    state = { metronome: Object.assign({}, state.metronome, st.metronome || {}), plan: st.plan || null };
    listeners.forEach((fn) => { try { fn(state, st.event || null); } catch (e) { console.error(e); } });
  };

  // Text only through textContent, never innerHTML.
  function h(tag, props, ...kids) {
    const n = document.createElement(tag);
    for (const [k, v] of Object.entries(props || {})) {
      if (v == null || v === false) continue;
      if (k === 'class') n.className = v;
      else if (k === 'text') n.textContent = v;
      else if (k.startsWith('on')) n.addEventListener(k.slice(2), v);
      else n.setAttribute(k, v === true ? '' : v);
    }
    for (const c of kids.flat()) if (c != null && c !== false) n.append(c instanceof Node ? c : document.createTextNode(String(c)));
    return n;
  }

  const clamp = (v) => Math.max(20, Math.min(240, Math.round(v)));
  const set = (changes) => post(Object.assign({ cmd: 'metronome' }, state.metronome, changes));

  // ---- the panel ----
  let dlg = null;
  function open() {
    if (dlg) return;
    const m = () => state.metronome;
    const bpmOut = h('output', { class: 'met-bpm' });
    const slider = h('input', { type: 'range', min: '20', max: '200', step: '1', 'aria-label': 'Tempo' });
    slider.addEventListener('input', () => { bpmOut.textContent = slider.value; });
    slider.addEventListener('change', () => set({ bpm: Number(slider.value) }));
    const nudge = (d) => h('button', { class: 'met-step', onclick: () => set({ bpm: clamp(m().bpm + d) }) }, d > 0 ? `+${d}` : `−${-d}`);
    const presets = [30, 40, 50, 60, 72, 80, 100].map((b) => h('button', { class: 'met-chip', onclick: () => set({ bpm: b }) }, String(b)));
    const seg = (label, key, opts) => {
      const btns = opts.map(([v, t]) => h('button', { onclick: () => set({ [key]: v }), 'data-v': String(v) }, t));
      return { row: h('div', { class: 'met-row' }, h('span', { class: 'met-label', text: label }), h('div', { class: 'met-seg' }, btns)), btns, key };
    };
    const accent = seg('Accent', 'beats', [[1, 'Off'], [2, '2'], [3, '3'], [4, '4']]);
    const clicks = seg('Clicks on', 'sub', [[1, 'Beats'], [2, 'Eighths']]);
    const vol = h('input', { type: 'range', min: '0', max: '1', step: '0.05', 'aria-label': 'Volume' });
    vol.addEventListener('change', () => set({ volume: Number(vol.value) }));
    const go = h('button', { class: 'met-go', onclick: () => set({ on: !m().on }) });

    dlg = h('dialog', { class: 'met-panel' },
      h('div', { class: 'met-head' },
        h('h2', { text: 'Metronome' }),
        h('button', { class: 'met-close', 'aria-label': 'Close', onclick: () => dlg.close() }, '✕')),
      h('div', { class: 'met-tempo' }, nudge(-5), nudge(-1), h('div', { class: 'met-read' }, bpmOut, h('span', { text: 'beats per minute' })), nudge(1), nudge(5)),
      slider,
      h('div', { class: 'met-chips' }, presets),
      accent.row,
      clicks.row,
      h('div', { class: 'met-row' }, h('span', { class: 'met-label', text: 'Volume' }), vol),
      go,
      h('p', { class: 'met-note', text: 'While you record, the clicks are saved with your playing, so a review can tell you where you stayed with them and where you drifted.' }));

    const draw = () => {
      const s = m();
      bpmOut.textContent = String(s.bpm);
      slider.value = String(s.bpm);
      vol.value = String(s.volume);
      for (const g of [accent, clicks]) for (const b of g.btns) b.classList.toggle('on', Number(b.dataset.v) === s[g.key]);
      go.textContent = s.on ? 'Stop' : 'Start';
      go.classList.toggle('on', s.on);
    };
    draw();
    listeners.add(draw);
    dlg.addEventListener('click', (e) => { if (e.target === dlg) dlg.close(); });  // tap outside closes
    dlg.addEventListener('close', () => { listeners.delete(draw); dlg.remove(); dlg = null; });
    document.body.append(dlg);
    dlg.showModal();
  }

  // A top-bar button that shows the tempo and lights up while the click is running.
  function button(existing) {
    const b = existing || h('button', {});
    b.classList.add('met-btn');
    b.hidden = false;
    b.setAttribute('aria-label', 'Metronome');
    b.addEventListener('click', open);
    const draw = () => {
      b.textContent = `♩ ${state.metronome.bpm}`;
      b.classList.toggle('on', state.metronome.on);
    };
    draw();
    listeners.add(draw);
    b._off = () => listeners.delete(draw);
    return b;
  }

  // ---- the block / recording panel ----
  // The app opens it when you tap the red recording pill or the amber plan pill, on whichever
  // screen is showing. One place for everything you do at the end of a block: move on to the next
  // one, take a breather, stretch the time, pause or stop. The app sends what it knows:
  // info: {paused, activeMs, plan: {label, goal, min, bpm, leftMs, pos, of, next: {label, meta, bpm}|null}|null}
  //       after: {label, meta, bpm}|null (no block running; the next block after the last one)
  // (bpm 0 or missing = the block has the click off)
  let panel = null;
  const clock = (ms) => {
    const s = Math.max(0, Math.round(ms / 1000));
    return s >= 3600
      ? `${Math.floor(s / 3600)}:${String(Math.floor(s / 60) % 60).padStart(2, '0')}:${String(s % 60).padStart(2, '0')}`
      : `${Math.floor(s / 60)}:${String(s % 60).padStart(2, '0')}`;
  };
  // Whether a plan block uses the click: amber "Click ♩ 45", or a quiet "No click" (same look as the plan card).
  const clickChip = (bpm) => (bpm
    ? h('span', { class: 'click-chip on', title: `Metronome on at ${bpm} bpm`, text: `Click ♩ ${bpm}` })
    : h('span', { class: 'click-chip off', title: 'Metronome off for this block', text: 'No click' }));
  function menu(info) {
    if (panel) panel.close();
    if (dlg) dlg.close();
    info = info || {};
    const act = (action) => () => { post({ cmd: 'menu', action }); panel && panel.close(); };
    const opened = Date.now();
    const p = info.plan;
    const paused = !!info.paused;
    const recClock = h('b', { class: 'bp-rec-clock' });
    const left = h('span', { class: 'bp-left' });
    const tick = () => {
      const since = paused ? 0 : Date.now() - opened;
      recClock.textContent = clock((info.activeMs || 0) + since);
      if (p) {
        const ms = (p.leftMs || 0) - since;
        left.textContent = ms > 0 ? `${clock(ms)} left of ${p.min} min${paused ? ' · paused' : ''}` : `Your ${p.min} minutes are up`;
        left.classList.toggle('over', ms <= 0);
      }
    };

    const kids = [];
    if (p) {
      kids.push(
        h('div', { class: 'bp-top' },
          h('span', { class: 'bp-tag', text: p.pos && p.of ? `Block ${p.pos} of ${p.of}` : 'Plan block' }),
          h('button', { class: 'bp-close', 'aria-label': 'Close', onclick: () => panel.close() }, '✕')),
        h('h2', { class: 'bp-title', text: p.label }),
        h('div', { class: 'bp-meta' }, clickChip(p.bpm), left),
        p.goal ? h('p', { class: 'bp-goal', text: p.goal }) : null);
      if (paused) {
        kids.push(h('button', { class: 'bp-go', onclick: act('resume') }, h('span', { text: 'Resume' })));
      } else if (p.next) {
        kids.push(h('button', { class: 'bp-go', onclick: act('next') },
          h('span', { class: 'bp-go-text' },
            h('small', { text: 'Next block' }),
            h('span', { text: p.next.label }),
            h('em', {}, clickChip(p.next.bpm), p.next.meta ? h('span', { text: p.next.meta }) : null)),
          h('span', { class: 'bp-go-arrow', 'aria-hidden': 'true', text: '→' })));
        kids.push(h('div', { class: 'bp-row' },
          h('button', { class: 'bp-soft', onclick: act('done') }, 'Done, take a breather'),
          h('button', { class: 'bp-soft', onclick: act('extend') }, '+5 min')));
      } else {
        kids.push(h('button', { class: 'bp-go', onclick: act('done') },
          h('span', { class: 'bp-go-text' }, h('small', { text: 'Last block' }), h('span', { text: 'Done with the plan' })),
          h('span', { class: 'bp-go-arrow', 'aria-hidden': 'true', text: '✓' })));
        kids.push(h('div', { class: 'bp-row' }, h('button', { class: 'bp-soft', onclick: act('extend') }, '+5 min')));
      }
    } else {
      kids.push(
        h('div', { class: 'bp-top' },
          h('span', { class: 'bp-tag rec', text: paused ? 'Paused' : 'Recording' }),
          h('button', { class: 'bp-close', 'aria-label': 'Close', onclick: () => panel.close() }, '✕')),
        h('h2', { class: 'bp-title', text: paused ? 'Recording is paused' : 'Pause or stop?' }),
        h('p', { class: 'bp-goal', text: paused
          ? 'Nothing you play is saved until you resume.'
          : 'Pause if something comes up: the session waits for you, up to an hour. Stop saves it under Sessions.' }));
      if (paused) kids.push(h('button', { class: 'bp-go', onclick: act('resume') }, h('span', { text: 'Resume' })));
      // Between blocks (after "Done, take a breather", or after the app reopened): the plan's next
      // block is still one tap away, so you never have to go back to the plan card for it.
      const a = info.after;
      if (a && !paused) {
        kids.push(h('button', { class: 'bp-go', onclick: act('next') },
          h('span', { class: 'bp-go-text' },
            h('small', { text: 'Next block' }),
            h('span', { text: a.label }),
            h('em', {}, clickChip(a.bpm), a.meta ? h('span', { text: a.meta }) : null)),
          h('span', { class: 'bp-go-arrow', 'aria-hidden': 'true', text: '→' })));
      }
    }
    // The recording itself, always at the bottom and always the same.
    kids.push(h('div', { class: 'bp-rec' + (paused ? ' paused' : '') },
      h('span', { class: 'bp-rec-dot', 'aria-hidden': 'true' }),
      h('span', { class: 'bp-rec-text' }, paused ? 'Paused ' : 'Recording ', recClock),
      paused ? null : h('button', { class: 'bp-chip', onclick: act('pause') }, 'Pause'),
      h('button', { class: 'bp-chip stop', onclick: act('stop') }, 'Stop & save')));

    panel = h('dialog', { class: 'bp-panel' }, kids);
    tick();
    const timer = setInterval(tick, 1000);
    panel.addEventListener('click', (e) => { if (e.target === panel) panel.close(); });  // tap outside closes
    panel.addEventListener('close', () => { clearInterval(timer); panel.remove(); panel = null; });
    document.body.append(panel);
    panel.showModal();
    return true;
  }

  window.WoodshedPractice = {
    menu,
    // Ends the running block and starts the one after it (the Music screen knows the plan).
    nextPlan: () => post({ cmd: 'menu', action: 'next' }),
    get state() { return state; },
    onChange(fn) { listeners.add(fn); return () => listeners.delete(fn); },
    open,
    button,
    // block: {id, label, goal, min, bpm (null = click off), bars?, pos?, of?, next?: {label, meta, bpm}}
    startPlan: (block) => post(Object.assign({ cmd: 'plan_start' }, block)),
    endPlan: (reason) => post({ cmd: 'plan_end', reason }),
  };

  const wire = () => { const b = document.getElementById('metbtn'); if (b) button(b); };
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', wire); else wire();
  post({ cmd: 'state' });
})();
