// Jake Web UI client — zero-dependency reactive micro-layer.
//
// Architecture:
//   1. `state` holds all UI and execution state in one plain object.
//   2. `h()` builds XSS-safe DOM nodes without `innerHTML` string concatenation.
//   3. `commit(...views)` flushes only the views affected by a state transition.
//   4. `transport` abstracts WebSocket vs mock runners (used by the docs demo).

const MAX_OUTPUT_LINES = 5000;
const STATUS_RESET_MS = 15000;
const STORAGE_KEY = 'jake.webui.v1';

const $ = s => document.querySelector(s);
const $$ = s => document.querySelectorAll(s);

// ============================================================================
// Safe DOM Micro-Builder (h / svg)
// ============================================================================

const SVG_NS = 'http://www.w3.org/2000/svg';

function appendChild(parent, child) {
  if (child === null || child === undefined || child === false) return;
  if (Array.isArray(child)) {
    for (const item of child) appendChild(parent, item);
    return;
  }
  parent.appendChild(
    typeof child === 'string' || typeof child === 'number'
      ? document.createTextNode(String(child))
      : child
  );
}

function h(tag, props, ...children) {
  const el = document.createElement(tag);
  if (props) {
    for (const [key, value] of Object.entries(props)) {
      if (value === null || value === undefined || value === false) continue;
      if (key === 'className' || key === 'class') el.className = value;
      else if (key === 'dataset') {
        for (const [dk, dv] of Object.entries(value)) {
          if (dv !== undefined && dv !== null) el.dataset[dk] = String(dv);
        }
      } else if (key === 'style' && typeof value === 'object') {
        Object.assign(el.style, value);
      } else if (key === 'value' && 'value' in el) {
        el.value = value;
      } else if (key === 'disabled') {
        el.disabled = Boolean(value);
      } else if (value === true) {
        el.setAttribute(key, '');
      } else {
        el.setAttribute(key, String(value));
      }
    }
  }
  appendChild(el, children);
  return el;
}

function svgEl(tag, attrs, ...children) {
  const el = document.createElementNS ? document.createElementNS(SVG_NS, tag) : document.createElement(tag);
  if (attrs) {
    for (const [k, v] of Object.entries(attrs)) {
      if (v !== undefined && v !== null) el.setAttribute(k, String(v));
    }
  }
  appendChild(el, children);
  return el;
}

function replaceChildren(node, ...children) {
  const frag = document.createDocumentFragment();
  appendChild(frag, children);
  node.innerHTML = '';
  node.appendChild(frag);
}

function playIcon(size = 11) {
  return svgEl('svg', { width: size, height: size, viewBox: '0 0 12 12', fill: 'currentColor', 'aria-hidden': 'true' },
    svgEl('path', { d: 'M2.5 1.8v8.4L10 6 2.5 1.8z' })
  );
}

function chevronIcon() {
  return svgEl('svg', { class: 'chevron', width: 10, height: 10, viewBox: '0 0 10 10', 'aria-hidden': 'true' },
    svgEl('path', { d: 'M2 3 L5 6 L8 3', stroke: 'currentColor', 'stroke-width': '1.5', fill: 'none', 'stroke-linecap': 'round' })
  );
}

// ============================================================================
// Single State Store
// ============================================================================

const state = {
  recipes: [],
  selected: null,
  taskState: {},
  // `running` identifies the requested root recipe; `activeTasks` tracks all
  // concurrently executing tasks when Jake runs with -j.
  running: null,
  activeTasks: new Set(),
  runStateReady: false,
  launchPending: null,
  start: 0,
  filter: '',
  paramValues: {},
  collapsedGroups: new Set(),
  pendingConfirm: null,
  connection: { status: 'disconnected', text: 'Connecting...' },
};

const timers = {
  elapsed: null,
  statusReset: null,
  copyReset: null,
};

let transport = null;
let confirmRestoreFocus = null;

function launchIsLocked() {
  return !state.runStateReady || !!state.running || !!state.launchPending;
}

function ensureTaskState(id) {
  if (!state.taskState[id]) {
    state.taskState[id] = { status: 'pending', duration: null, output: [] };
  }
  return state.taskState[id];
}

// Commit renders only the views affected by a transition, in deterministic order.
const VIEW_ORDER = ['search', 'list', 'detail', 'output', 'status', 'confirm'];
const VIEW_RENDERERS = {
  search: renderSearchChrome,
  list: () => renderRecipes(false),
  listKeepFocus: () => renderRecipes(true),
  detail: renderDetail,
  output: renderOutput,
  status: renderStatus,
  confirm: renderConfirm,
};

function commit(...views) {
  const dirty = new Set(views);
  if (dirty.has('listKeepFocus')) dirty.delete('list');
  for (const name of VIEW_ORDER) {
    if (name === 'list' && dirty.has('listKeepFocus')) {
      VIEW_RENDERERS.listKeepFocus();
    } else if (dirty.has(name)) {
      VIEW_RENDERERS[name]();
    }
  }
}

// ============================================================================
// Persistence
// ============================================================================

function loadUiState() {
  try {
    const saved = JSON.parse(localStorage.getItem(STORAGE_KEY) || '{}');
    state.collapsedGroups = new Set(saved.collapsed || []);
    state.paramValues = saved.params || {};
    state.filter = saved.filter || '';
    state.selected = saved.selected || null;
    if (state.filter) $('#searchInput').value = state.filter;
    renderSearchChrome();
  } catch (e) { /* corrupt state is not worth breaking the UI over */ }
}

function saveUiState() {
  try {
    localStorage.setItem(STORAGE_KEY, JSON.stringify({
      collapsed: [...state.collapsedGroups],
      params: state.paramValues,
      filter: state.filter,
      selected: state.selected,
    }));
  } catch (e) { /* storage full/disabled — ignore */ }
}

// ============================================================================
// Transport Seam (WebSocket default, overridable for interactive demo)
// ============================================================================

function createWebSocketTransport() {
  let ws = null;
  let reconnectAttempts = 0;
  let handlers = {};

  function open() {
    const protocol = location.protocol === 'https:' ? 'wss:' : 'ws:';
    ws = new WebSocket(`${protocol}//${location.host}/ws`);
    ws.onopen = () => {
      reconnectAttempts = 0;
      handlers.onOpen?.();
    };
    ws.onclose = () => {
      handlers.onClose?.();
      const delay = Math.min(1000 * Math.pow(2, reconnectAttempts), 30000);
      reconnectAttempts++;
      setTimeout(open, delay);
    };
    ws.onerror = () => handlers.onError?.();
    ws.onmessage = (event) => {
      try {
        handlers.onMessage?.(JSON.parse(event.data));
      } catch (e) {
        console.error('Invalid message:', event.data);
      }
    };
  }

  return {
    connect(h) { handlers = h; open(); },
    send(payload) {
      if (ws && ws.readyState === WebSocket.OPEN) {
        ws.send(JSON.stringify(payload));
        return true;
      }
      return false;
    },
    isOpen: () => Boolean(ws && ws.readyState === WebSocket.OPEN),
    rawSocket: () => ws,
  };
}

function connectTransport(customTransport) {
  transport = customTransport || (typeof window !== 'undefined' && window.JAKE_WEBUI_TRANSPORT) || createWebSocketTransport();
  transport.connect({
    onOpen() {
      // Keep launch controls locked until the server sends authoritative run_state.
      state.runStateReady = false;
      state.connection = { status: 'connected', text: 'Connected' };
      commit('status');
    },
    onClose() {
      state.pendingConfirm = null;
      if (state.running) {
        appendTaskOutput(state.running, { type: 'warning', text: 'Connection lost — run state unknown' });
        for (const id of Object.keys(state.taskState)) {
          if (state.taskState[id].status === 'running') state.taskState[id].status = 'pending';
        }
        endRun();
      }
      state.activeTasks.clear();
      state.launchPending = null;
      state.runStateReady = false;
      state.connection = { status: 'disconnected', text: 'Disconnected' };
      commit('listKeepFocus', 'detail', 'status', 'confirm');
    },
    onError() {
      state.connection = { status: 'disconnected', text: 'Error' };
      commit('status');
    },
    onMessage: handleServerMessage,
  });
}

// ============================================================================
// Server Message Reducer
// ============================================================================

function handleServerMessage(msg) {
  switch (msg.type) {
    case 'init':
      state.recipes = (msg.recipes || []).map(r => ({
        id: r.name,
        group: r.external || r.group || 'other',
        desc: r.desc || '',
        deps: r.deps || [],
        params: r.params || [],
        default: r.default || false,
        cmd: r.cmd || [],
      }));
      if (msg.path && $('#headerPath')) {
        $('#headerPath').textContent = msg.path;
      }
      initTaskState();
      if (state.selected && !state.taskState[state.selected]) state.selected = null;
      state.connection = {
        status: 'connected',
        text: state.runStateReady ? 'Ready' : 'Synchronizing run state...',
      };
      commit('list', 'detail', 'status');
      break;

    case 'run_state':
      applyRunState(msg);
      break;

    case 'task_start': {
      const task = ensureTaskState(msg.name);
      task.status = 'running';
      task.duration = null;
      if (!state.activeTasks.has(msg.name)) task.output = [];
      state.activeTasks.add(msg.name);
      if (state.selected === msg.name) renderOutput();
      appendTaskOutput(msg.name, { type: 'task', text: `${msg.name}` });
      updateRecipeStatus(msg.name);
      commit('detail', 'status');
      break;
    }

    case 'command':
      if (msg.task) appendTaskOutput(msg.task, { type: 'cmd', text: msg.cmd });
      break;

    case 'output':
      if (msg.task) appendTaskOutput(msg.task, { type: msg.stderr ? 'error' : '', text: msg.line });
      break;

    case 'task_complete': {
      const task = ensureTaskState(msg.name);
      state.activeTasks.delete(msg.name);
      task.status = msg.success ? 'success' : 'failed';
      task.duration = msg.duration_ms;
      appendTaskOutput(msg.name, {
        type: msg.success ? 'success' : 'error',
        text: `${msg.success ? 'Completed' : 'Failed'} in ${fmt(msg.duration_ms)}`,
      });
      updateRecipeStatus(msg.name);
      commit('detail', 'status');
      break;
    }

    case 'summary': {
      // Summary completes result reporting; run_state { running: false } releases the lock.
      const summaryTarget = msg.recipe || state.running;
      if (summaryTarget && state.taskState[summaryTarget]) {
        appendTaskOutput(summaryTarget, {
          type: 'info',
          text: `Summary: ${msg.tasks_run} tasks, ${msg.tasks_failed} failed, ${fmt(msg.total_ms)} total`,
        });
      }
      state.pendingConfirm = null;
      commit('detail', 'status', 'confirm');
      break;
    }

    case 'error': {
      const errorTarget = state.launchPending || state.selected || state.running;
      if (errorTarget) appendTaskOutput(errorTarget, { type: 'error', text: msg.message || 'Unknown error' });
      state.launchPending = null;
      state.pendingConfirm = null;
      commit('detail', 'status', 'confirm');
      break;
    }

    case 'confirm':
      state.pendingConfirm = {
        confirmId: msg.confirmId,
        task: msg.task,
        message: msg.message,
      };
      commit('status', 'confirm');
      break;
  }
}

function applyRunState(msg) {
  state.runStateReady = true;
  const names = Array.isArray(msg.active_tasks) ? msg.active_tasks.filter(n => typeof n === 'string') : [];
  state.activeTasks = new Set(names);

  if (msg.running) {
    const recipe = typeof msg.recipe === 'string' && msg.recipe ? msg.recipe : (state.running || null);
    state.launchPending = null;
    if (recipe) {
      if (state.running !== recipe || !timers.elapsed) {
        beginRun(recipe, Number.isFinite(msg.started_ms) ? msg.started_ms : Date.now());
      } else if (Number.isFinite(msg.started_ms)) {
        state.start = msg.started_ms;
      }
    }
    state.activeTasks.forEach(name => {
      const task = ensureTaskState(name);
      task.status = 'running';
      task.duration = null;
      updateRecipeStatus(name);
    });
  } else {
    state.launchPending = null;
    if (state.running) endRun();
    state.activeTasks.clear();
  }

  commit('detail', 'status');
}

// ============================================================================
// Run Lifecycle
// ============================================================================

function beginRun(id, startedMs = Date.now()) {
  clearTimeout(timers.statusReset);
  clearStaleStatuses(id);
  state.running = id;
  state.start = startedMs;
  clearInterval(timers.elapsed);
  timers.elapsed = setInterval(() => {
    $('#elapsed').textContent = fmt(Date.now() - state.start);
  }, 100);
}

function endRun() {
  state.running = null;
  clearInterval(timers.elapsed);
  timers.elapsed = null;
  scheduleStatusReset();
}

function clearStaleStatuses(exceptId) {
  let changed = false;
  for (const id of Object.keys(state.taskState)) {
    if (id === exceptId) continue;
    const s = state.taskState[id];
    if (s.status === 'success' || s.status === 'failed') {
      s.status = 'pending';
      s.duration = null;
      changed = true;
      updateRecipeStatus(id);
    }
  }
  if (changed && state.selected) renderDetail();
}

function scheduleStatusReset() {
  clearTimeout(timers.statusReset);
  timers.statusReset = setTimeout(() => {
    if (state.running) return;
    clearStaleStatuses(null);
    $('#elapsed').textContent = '0.00s';
    renderStatus();
  }, STATUS_RESET_MS);
}

function initTaskState() {
  const prevTasks = state.taskState;
  const prevParams = state.paramValues;
  const nextTasks = {};
  const nextParams = {};

  state.recipes.forEach(r => {
    nextTasks[r.id] = prevTasks[r.id] || { status: 'pending', duration: null, output: [] };
    nextParams[r.id] = {};
    if (r.params) {
      r.params.forEach(p => {
        const previous = prevParams[r.id]?.[p.name];
        nextParams[r.id][p.name] = previous !== undefined ? previous : (p.default || '');
      });
    }
  });

  state.taskState = nextTasks;
  state.paramValues = nextParams;

  if (state.selected && !state.taskState[state.selected]) {
    state.selected = state.recipes[0]?.id || null;
  }
  if (state.running && !state.taskState[state.running]) {
    endRun();
  }
}

function appendTaskOutput(id, entry) {
  const out = ensureTaskState(id).output;
  out.push(entry);
  const overflow = out.length - MAX_OUTPUT_LINES;
  if (overflow > 0) out.splice(0, overflow);
  if (state.selected === id) {
    appendOutputLine(entry, overflow > 0);
  }
}

// ============================================================================
// Actions
// ============================================================================

function selectRecipe(id) {
  if (state.selected === id) return;

  const prevEl = $(`.recipe[data-id="${cssEscape(state.selected)}"]`);
  if (prevEl) {
    prevEl.classList.remove('selected');
    prevEl.setAttribute('aria-selected', 'false');
  }

  state.selected = id;

  const newEl = $(`.recipe[data-id="${cssEscape(id)}"]`);
  if (newEl) {
    newEl.classList.add('selected');
    newEl.setAttribute('aria-selected', 'true');
  }

  commit('detail', 'output');
  saveUiState();
}

function toggleGroup(group) {
  if (state.collapsedGroups.has(group)) state.collapsedGroups.delete(group);
  else state.collapsedGroups.add(group);
  commit('listKeepFocus');
  saveUiState();
}

function runSelected(dryRun = false) {
  if (state.selected) runRecipe(state.selected, dryRun);
}

function runRecipe(id, dryRun = false) {
  if (!state.taskState[id] || state.taskState[id].status === 'running' || launchIsLocked()) return;

  selectRecipe(id);

  const s = state.taskState[id];
  s.duration = null;
  s.output = [];
  state.launchPending = id;

  updateRecipeStatus(id);
  commit('detail', 'output', 'status');

  const params = state.paramValues[id] || {};
  if (!transport || !transport.send({ action: 'run', recipe: id, params, dryRun })) {
    appendTaskOutput(id, { type: 'error', text: 'Not connected to server' });
    s.status = 'failed';
    state.launchPending = null;
    endRun();
    updateRecipeStatus(id);
    commit('detail', 'status');
  }
}

function stopRunning() {
  if (!state.running) return;

  const id = state.running;
  state.pendingConfirm = null;

  if (transport && transport.send({ action: 'stop' })) {
    appendTaskOutput(id, { type: 'warning', text: 'Stopping...' });
    commit('status', 'confirm');
    return;
  }

  const s = state.taskState[id];
  s.status = 'failed';
  s.duration = Date.now() - state.start;
  appendTaskOutput(id, { type: 'error', text: 'Stopped by user' });
  endRun();
  updateRecipeStatus(id);
  commit('detail', 'status', 'confirm');
}

function respondConfirm(approved) {
  if (!state.pendingConfirm) return;
  transport?.send({
    action: 'confirm',
    confirmId: state.pendingConfirm.confirmId,
    approved,
  });
  state.pendingConfirm = null;
  commit('status', 'confirm');
}

function clearOutput() {
  if (state.selected && state.taskState[state.selected]) {
    state.taskState[state.selected].output = [];
    renderOutput();
  }
}

function copyOutput() {
  if (!state.selected || !state.taskState[state.selected]) return;
  const text = state.taskState[state.selected].output.map(l => l.text).join('\n');
  const btn = $('#copyBtn');
  Promise.resolve(navigator.clipboard.writeText(text)).then(() => {
    if (!btn) return;
    btn.textContent = 'Copied';
    btn.classList.add('copied');
    clearTimeout(timers.copyReset);
    timers.copyReset = setTimeout(() => {
      btn.textContent = 'Copy';
      btn.classList.remove('copied');
    }, 1500);
  }).catch(() => {});
}

// ============================================================================
// Event Wiring
// ============================================================================

function setupEvents() {
  $('#searchInput').addEventListener('input', e => {
    state.filter = e.target.value.toLowerCase();
    commit('search', 'list');
    saveUiState();
  });

  const searchClear = $('#searchClear');
  if (searchClear) {
    searchClear.addEventListener('click', () => {
      state.filter = '';
      $('#searchInput').value = '';
      commit('search', 'list');
      saveUiState();
      $('#searchInput').focus();
    });
  }

  const list = $('#recipeList');
  list.addEventListener('click', e => {
    const play = e.target.closest('.recipe-play');
    if (play) {
      e.stopPropagation();
      runRecipe(play.closest('.recipe').dataset.id);
      return;
    }
    const title = e.target.closest('.recipe-group-title');
    if (title) {
      toggleGroup(title.dataset.group);
      return;
    }
    const recipe = e.target.closest('.recipe');
    if (recipe) selectRecipe(recipe.dataset.id);
  });
  list.addEventListener('focusin', e => {
    const recipe = e.target.closest('.recipe');
    if (recipe) selectRecipe(recipe.dataset.id);
  });

  $('#detailPanel').addEventListener('click', e => {
    const dep = e.target.closest('.dep-badge');
    if (dep) selectRecipe(dep.dataset.dep);
  });

  $('#paramsList').addEventListener('input', e => {
    const input = e.target.closest('.param-input');
    if (input && state.selected) {
      state.paramValues[state.selected][input.dataset.param] = input.value;
      saveUiState();
    }
  });

  $('#runBtn').addEventListener('click', () => runSelected(false));
  $('#dryRunBtn').addEventListener('click', () => runSelected(true));
  $('#stopBtn').addEventListener('click', stopRunning);
  $('#copyBtn').addEventListener('click', copyOutput);
  $('#clearBtn').addEventListener('click', clearOutput);
  $('#confirmCancelBtn').addEventListener('click', () => respondConfirm(false));
  $('#confirmOkBtn').addEventListener('click', () => respondConfirm(true));

  // Native <dialog> cancel event fires on Escape — decline cleanly.
  $('#confirmOverlay').addEventListener('cancel', e => {
    e.preventDefault();
    respondConfirm(false);
  });

  setupKeyboard();
}

function setupKeyboard() {
  document.addEventListener('keydown', e => {
    if (state.pendingConfirm) {
      if (e.key === 'Escape') {
        e.preventDefault();
        respondConfirm(false);
      }
      return;
    }

    if ((e.ctrlKey || e.metaKey) && e.key === 'k') {
      e.preventDefault();
      $('#searchInput').focus();
      return;
    }

    const active = document.activeElement;
    const isInput = active && (active.tagName === 'INPUT' || active.tagName === 'TEXTAREA');

    if (e.key === 'Escape') {
      if (isInput) {
        active.blur();
      } else if (state.running) {
        stopRunning();
      } else if (active) {
        active.blur();
      }
      return;
    }

    if (active === $('#searchInput')) {
      if (e.key === 'ArrowDown') {
        e.preventDefault();
        const first = $('.recipe');
        if (first) first.focus();
      }
      return;
    }

    if (isInput) return;

    const recipeEls = [...$$('.recipe')];
    const idx = recipeEls.indexOf(active);

    if (e.key === 'ArrowDown' || e.key === 'j') {
      e.preventDefault();
      if (!recipeEls.length) return;
      recipeEls[idx === -1 || idx === recipeEls.length - 1 ? 0 : idx + 1].focus();
    } else if (e.key === 'ArrowUp' || e.key === 'k') {
      e.preventDefault();
      if (!recipeEls.length) return;
      recipeEls[idx <= 0 ? recipeEls.length - 1 : idx - 1].focus();
    } else if (e.key === 'Enter' && state.selected) {
      const isOnRecipe = active?.classList?.contains?.('recipe');
      const isOnButton = active?.tagName === 'BUTTON';
      if (isOnRecipe || !isOnButton) {
        e.preventDefault();
        runSelected(e.shiftKey);
      }
    }
  });
}

// ============================================================================
// Renderers (Pure projections of `state`)
// ============================================================================

function renderSearchChrome() {
  const kbd = $('#searchKbd');
  const clear = $('#searchClear');
  const hasFilter = state.filter.length > 0;
  if (kbd) kbd.hidden = hasFilter;
  if (clear) clear.hidden = !hasFilter;
}

function statusIconNode(status) {
  if (status === 'running') return h('span', { className: 'spinner' });
  if (status === 'success') return '\u2713';
  if (status === 'failed') return '\u2717';
  return '\u25CB';
}

function renderRecipes(restoreFocus = false) {
  const focusedId = document.activeElement?.dataset?.id;

  const filtered = state.recipes.filter(r =>
    r.id.toLowerCase().includes(state.filter) ||
    (r.desc && r.desc.toLowerCase().includes(state.filter)) ||
    (r.group && r.group.toLowerCase().includes(state.filter))
  );

  $('#recipeCount').textContent = String(filtered.length);

  const groups = {};
  filtered.forEach(r => {
    (groups[r.group] ||= []).push(r);
  });

  const sortedGroups = Object.keys(groups).sort((a, b) => {
    const aExt = a === 'Makefile' || a === 'Justfile';
    const bExt = b === 'Makefile' || b === 'Justfile';
    if (aExt && !bExt) return 1;
    if (!aExt && bExt) return -1;
    return a.localeCompare(b);
  });

  const listEl = $('#recipeList');
  if (!sortedGroups.length) {
    replaceChildren(listEl, h('div', { className: 'recipe-empty' }, 'No recipes match filter'));
    return;
  }

  const groupNodes = sortedGroups.map(group => {
    const items = groups[group];
    const isCollapsed = state.collapsedGroups.has(group);
    return h('div', { className: `recipe-group${isCollapsed ? ' collapsed' : ''}` },
      h('div', {
        className: 'recipe-group-title',
        dataset: { group },
        role: 'button',
        'aria-expanded': String(!isCollapsed),
      },
        chevronIcon(),
        h('span', null, group),
        h('span', { className: 'recipe-group-count' }, items.length)
      ),
      items.map(r => {
        const s = state.taskState[r.id] || { status: 'pending' };
        const isSelected = state.selected === r.id;
        return h('div', {
          className: `recipe${isSelected ? ' selected' : ''}`,
          dataset: { id: r.id },
          tabindex: '0',
          role: 'option',
          'aria-selected': String(isSelected),
        },
          h('span', { className: `recipe-icon ${s.status}` }, statusIconNode(s.status)),
          h('span', { className: 'recipe-name' }, r.id),
          r.default ? h('span', { className: 'recipe-badge default' }, 'default') : null,
          h('button', {
            type: 'button',
            className: 'recipe-play',
            tabindex: '-1',
            title: 'Run',
            'aria-label': `Run ${r.id}`,
          }, '\u25B6')
        );
      })
    );
  });

  replaceChildren(listEl, groupNodes);

  if (restoreFocus && focusedId) {
    const el = $(`.recipe[data-id="${cssEscape(focusedId)}"]`);
    if (el) el.focus();
  }
}

function updateRecipeStatus(id) {
  const el = $(`.recipe[data-id="${cssEscape(id)}"]`);
  if (!el) return;

  const s = state.taskState[id] || { status: 'pending' };
  const iconEl = el.querySelector('.recipe-icon');
  if (iconEl) {
    iconEl.className = `recipe-icon ${s.status}`;
    replaceChildren(iconEl, statusIconNode(s.status));
  }

  el.classList.toggle('selected', state.selected === id);
  el.setAttribute('aria-selected', String(state.selected === id));
}

function renderDetail() {
  if (!state.selected) {
    $('#detailPanel').classList.remove('visible');
    $('#emptyState').style.display = 'flex';
    $('#outputSection').style.display = 'none';
    return;
  }

  const r = state.recipes.find(x => x.id === state.selected);
  if (!r) return;

  const s = state.taskState[state.selected] || { status: 'pending', output: [] };

  $('#emptyState').style.display = 'none';
  $('#detailPanel').classList.add('visible');
  $('#outputSection').style.display = 'flex';

  $('#detailName').textContent = r.id;

  const statusClass = s.status === 'pending' ? '' : s.status;
  const statusText = s.status === 'pending' ? 'Not run'
    : s.status === 'running' ? 'Running...'
    : s.status === 'success' ? 'Completed' : 'Failed';
  $('#detailStatus').className = statusClass ? `detail-status ${statusClass}` : 'detail-status';
  $('#detailStatus').textContent = statusText;
  $('#detailTime').textContent = s.duration != null ? fmt(s.duration) : '';

  $('#detailDesc').textContent = r.desc || 'No description';

  if (r.deps && r.deps.length) {
    replaceChildren($('#detailDeps'),
      h('div', { className: 'dep-list' },
        r.deps.map(d => h('button', { type: 'button', className: 'dep-badge', dataset: { dep: d } }, d))
      )
    );
  } else {
    replaceChildren($('#detailDeps'),
      h('span', { style: { color: 'var(--text-muted)', fontStyle: 'italic' } }, 'none')
    );
  }

  replaceChildren($('#detailGroup'), h('span', { className: 'group-pill' }, r.group));

  if (r.params && r.params.length) {
    $('#paramsSection').style.display = 'block';
    replaceChildren($('#paramsList'),
      r.params.map(p => h('div', { className: 'param-row' },
        h('span', { className: 'param-name' }, p.name),
        h('input', {
          type: 'text',
          className: 'param-input',
          dataset: { param: p.name },
          value: state.paramValues[r.id]?.[p.name] || '',
          placeholder: p.default || 'required',
          'aria-label': `Parameter ${p.name}`,
        }),
        p.default ? h('span', { className: 'param-default' }, `default: ${p.default}`) : null
      ))
    );
  } else {
    $('#paramsSection').style.display = 'none';
  }

  if (r.cmd && r.cmd.length) {
    replaceChildren($('#cmdBlock'),
      h('div', { className: 'detail-label' }, 'Commands'),
      h('div', { className: 'cmd-content' }, r.cmd.map(renderCmdLine))
    );
    $('#cmdBlock').style.display = 'flex';
  } else {
    $('#cmdBlock').style.display = 'none';
  }

  const runBtn = $('#runBtn');
  replaceChildren(
    runBtn,
    s.status === 'running'
      ? [h('span', { className: 'spinner' }), ' Running...']
      : [playIcon(11), ' Run']
  );
  runBtn.disabled = launchIsLocked();
  $('#dryRunBtn').disabled = launchIsLocked();
  $('#stopBtn').style.display = state.running ? 'inline-flex' : 'none';
}

function renderCmdLine(line) {
  if (/^\s*#/.test(line)) {
    return h('div', { className: 'cmd-line' }, h('span', { className: 'comment' }, line));
  }
  const nodes = [];
  let rest = line;
  const token = /("[^"]*"|'[^']*')|(\{\{[^}]+\}\}|\$[A-Za-z_][A-Za-z0-9_]*)|(@\w+)/;
  while (rest.length) {
    const m = rest.match(token);
    if (!m) { nodes.push(rest); break; }
    if (m.index > 0) nodes.push(rest.slice(0, m.index));
    if (m[1]) nodes.push(h('span', { className: 'string' }, m[1]));
    else if (m[2]) nodes.push(h('span', { className: 'variable' }, m[2]));
    else nodes.push(h('span', { className: 'keyword' }, m[3]));
    rest = rest.slice(m.index + m[0].length);
  }
  return h('div', { className: 'cmd-line' }, nodes);
}

// ============================================================================
// Output Rendering (O(1) streaming append fast path)
// ============================================================================

function outputLineEl(entry) {
  return h('div', {
    className: entry.type === 'task' ? 'out-task' : (entry.type ? `out-line ${entry.type}` : 'out-line'),
  }, entry.text);
}

function outputIsSticky(out) {
  return out.scrollHeight - out.scrollTop - out.clientHeight < 40;
}

function updateOutputCount() {
  const el = $('#outputCount');
  if (!el) return;
  const count = (state.selected && state.taskState[state.selected]?.output?.length) || 0;
  el.textContent = count > 0 ? `${count} ${count === 1 ? 'line' : 'lines'}` : '';
}

function appendOutputLine(entry, trimmed) {
  const out = $('#output');
  const placeholder = out.querySelector('.out-line.muted');
  if (placeholder && out.children.length === 1) out.innerHTML = '';

  const sticky = outputIsSticky(out);
  if (trimmed && out.firstChild) out.removeChild(out.firstChild);
  out.appendChild(outputLineEl(entry));
  if (sticky) out.scrollTop = out.scrollHeight;
  updateOutputCount();
}

function renderOutput() {
  if (!state.selected) return;
  const s = state.taskState[state.selected] || { output: [] };
  const out = $('#output');

  if (!s.output || s.output.length === 0) {
    replaceChildren(out, h('div', { className: 'out-line muted' }, 'No output yet. Press Enter or click Run to execute.'));
    updateOutputCount();
    return;
  }

  replaceChildren(out, s.output.map(outputLineEl));
  out.scrollTop = out.scrollHeight;
  updateOutputCount();
}

// ============================================================================
// Status & Confirm Dialog Renderers
// ============================================================================

function renderStatus() {
  const dot = $('#statusDot');
  const txt = $('#statusText');

  if (state.connection.status === 'disconnected') {
    dot.className = 'status-dot disconnected';
    txt.textContent = state.connection.text;
    return;
  }

  if (!state.runStateReady) {
    dot.className = 'status-dot disconnected';
    txt.textContent = 'Synchronizing run state...';
    return;
  }

  if (state.pendingConfirm && state.running) {
    dot.className = 'status-dot running';
    txt.textContent = `Confirm: ${state.pendingConfirm.task}`;
  } else if (state.running) {
    dot.className = 'status-dot running';
    txt.textContent = `Running: ${state.running}`;
  } else {
    const statuses = Object.values(state.taskState);
    const success = statuses.filter(s => s.status === 'success').length;
    const failed = statuses.filter(s => s.status === 'failed').length;

    if (failed > 0) {
      dot.className = 'status-dot failed';
      txt.textContent = `${failed} failed`;
    } else if (success > 0) {
      dot.className = 'status-dot success';
      txt.textContent = `${success} completed`;
    } else {
      dot.className = 'status-dot connected';
      txt.textContent = 'Ready';
    }
  }
}

function renderConfirm() {
  const dialog = $('#confirmOverlay');
  if (!dialog) return;

  if (state.pendingConfirm) {
    $('#confirmTask').textContent = state.pendingConfirm.task;
    $('#confirmMessage').textContent = state.pendingConfirm.message;
    if (!dialog.open) {
      confirmRestoreFocus = document.activeElement;
      if (typeof dialog.showModal === 'function') dialog.showModal();
      else dialog.setAttribute('open', '');
      $('#confirmCancelBtn').focus();
    }
  } else {
    if (dialog.open) {
      if (typeof dialog.close === 'function') dialog.close();
      else dialog.removeAttribute('open');
    }
    if (confirmRestoreFocus && document.contains(confirmRestoreFocus)) {
      confirmRestoreFocus.focus?.();
    }
    confirmRestoreFocus = null;
  }
}

// ============================================================================
// Utilities & Public Hook
// ============================================================================

function cssEscape(value) {
  return (window.CSS && CSS.escape) ? CSS.escape(String(value)) : String(value).replace(/["\\]/g, '\\$&');
}

function fmt(ms) { return (ms / 1000).toFixed(2) + 's'; }

if (typeof window !== 'undefined') {
  window.JakeWebUI = {
    selectRecipe,
    runRecipe,
    getState: () => state,
  };
}

// ============================================================================
// Boot
// ============================================================================

loadUiState();
setupEvents();
connectTransport();
