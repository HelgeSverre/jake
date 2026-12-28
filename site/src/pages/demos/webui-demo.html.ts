import type { APIRoute } from 'astro';
import fs from 'node:fs';
import path from 'node:path';

export const prerender = true;

// Build /demos/webui-demo.html directly from src/webui/{index.html,style.css,app.js}
// so the interactive marketing demo never drifts from the real embedded Web UI.
// Prefer ../src/webui (monorepo local & Git-connected builds), falling back to
// ./src/webui-assets (staged by `jake web.deploy` when Vercel uploads only site/).
const monorepoWebuiDir = path.resolve(process.cwd(), '../src/webui');
const stagedWebuiDir = path.resolve(process.cwd(), 'src/webui-assets');
const webuiDir = fs.existsSync(path.join(monorepoWebuiDir, 'index.html'))
  ? monorepoWebuiDir
  : stagedWebuiDir;

const demoOverlayCss = `
/* Demo badge + Guided Tour overlay */
.demo-pill {
  font-family: var(--font-sans);
  font-size: 10px;
  font-weight: 600;
  text-transform: uppercase;
  letter-spacing: 0.06em;
  padding: 2px 7px;
  border-radius: var(--radius-sm);
  background: rgba(244, 63, 94, 0.14);
  color: var(--color-accent);
}
.tour-btn {
  position: fixed;
  bottom: 42px;
  right: 16px;
  z-index: 900;
  height: 32px;
  padding: 0 13px;
  border: none;
  border-radius: var(--radius-full);
  background: var(--color-accent);
  color: #fff;
  font: 500 12px/1 var(--font-sans);
  cursor: pointer;
  display: inline-flex;
  align-items: center;
  gap: 6px;
  box-shadow: 0 8px 24px rgba(0, 0, 0, 0.45);
  transition: background-color 140ms ease;
}
.tour-btn:hover { background: var(--color-accent-hover); }
.tour-btn[hidden] { display: none; }
.tour-backdrop {
  position: fixed;
  inset: 0;
  z-index: 950;
  background: rgba(0, 0, 0, 0.55);
  display: none;
}
.tour-backdrop.active { display: block; }
.tour-highlight {
  position: relative;
  z-index: 960 !important;
  box-shadow: 0 0 0 2px var(--color-accent), 0 0 0 6px rgba(244, 63, 94, 0.18);
  border-radius: var(--radius-md);
}
.tour-tooltip {
  position: fixed;
  z-index: 970;
  width: 280px;
  padding: 16px;
  border-radius: 10px;
  background: var(--bg-surface);
  border: 1px solid var(--border-light);
  box-shadow: 0 20px 50px rgba(0, 0, 0, 0.65);
  display: none;
}
.tour-step {
  font-size: 10px;
  font-weight: 600;
  text-transform: uppercase;
  letter-spacing: 0.06em;
  color: var(--color-accent);
  margin-bottom: 6px;
}
.tour-tooltip h4 {
  font-size: 14px;
  font-weight: 600;
  color: var(--text-primary);
  margin-bottom: 6px;
}
.tour-tooltip p {
  font-size: 12px;
  color: var(--text-secondary);
  line-height: 1.5;
  margin-bottom: 14px;
}
.tour-actions {
  display: flex;
  justify-content: flex-end;
  gap: 8px;
}
`;

const demoBootstrapJs = `
(function () {
  // Demo recipes & realistic simulated streaming outputs
  const DEMO_RECIPES = [
    { name: 'build', group: 'core', desc: 'Build the project with release optimizations', deps: [], params: [], default: true, cmd: ['zig build -Doptimize=ReleaseFast'] },
    { name: 'test', group: 'core', desc: 'Run the full test suite', deps: ['build'], params: [], default: false, cmd: ['zig build test'] },
    { name: 'deploy', group: 'core', desc: 'Deploy release binary to production', deps: ['build', 'test'], params: [{ name: 'env', default: 'production' }], default: false, cmd: ['@confirm "Deploy to production?"', 'rsync -avz ./zig-out/ server:/app/', 'ssh server "systemctl restart app"'] },
    { name: 'lint', group: 'quality', desc: 'Check code formatting and lint rules', deps: [], params: [], default: false, cmd: ['zig fmt --check src/'] },
    { name: 'bench', group: 'quality', desc: 'Run performance benchmarks with hyperfine', deps: ['build'], params: [], default: false, cmd: ['hyperfine "./zig-out/bin/app"'] },
    { name: 'dev', group: 'dev', desc: 'Start local dev server with hot reload', deps: [], params: [{ name: 'port', default: '3000' }], default: false, cmd: ['zig build run -- --port {{port}}'] },
    { name: 'clean', group: 'dev', desc: 'Remove build artifacts and caches', deps: [], params: [], default: false, cmd: ['rm -rf zig-out/ .zig-cache/'] },
    { name: 'docs', group: 'dev', desc: 'Generate static documentation site', deps: [], params: [], default: false, cmd: ['npm --prefix site run build'] }
  ];

  const SIM_LINES = {
    build: [
      [180, 'command', 'zig build -Doptimize=ReleaseFast'],
      [420, 'output', 'Compiling src/main.zig...'],
      [780, 'output', 'Compiling src/frontend/parser.zig...'],
      [1120, 'output', 'Compiling src/runtime/executor.zig...'],
      [1480, 'output', 'Linking zig-out/bin/app (ReleaseFast)...']
    ],
    test: [
      [160, 'command', 'zig build test'],
      [450, 'output', 'Running 47 unit tests...'],
      [820, 'output', '  parser & lexer ........ 20 passed'],
      [1180, 'output', '  executor & cache ...... 15 passed'],
      [1520, 'output', '  parallel & webui ...... 12 passed']
    ],
    deploy: [
      [180, 'command', 'rsync -avz ./zig-out/ server:/app/'],
      [560, 'output', 'sending incremental file list'],
      [900, 'output', 'bin/app (1.42 MB)'],
      [1260, 'command', 'ssh server "systemctl restart app"'],
      [1600, 'output', 'Service app.service restarted cleanly']
    ],
    lint: [
      [150, 'command', 'zig fmt --check src/'],
      [520, 'output', 'Checked 34 files — all formatted']
    ],
    bench: [
      [160, 'command', 'hyperfine "./zig-out/bin/app"'],
      [520, 'output', 'Benchmark 1: ./zig-out/bin/app'],
      [980, 'output', '  Time (mean ± σ):   1.8 ms ± 0.2 ms'],
      [1300, 'output', '  Range (min … max): 1.6 ms … 2.3 ms']
    ],
    dev: [
      [160, 'command', 'zig build run -- --port 3000'],
      [480, 'output', 'Listening on http://127.0.0.1:3000'],
      [880, 'output', 'Watching src/ for changes...']
    ],
    clean: [
      [150, 'command', 'rm -rf zig-out/ .zig-cache/'],
      [460, 'output', 'Removed build artifacts']
    ],
    docs: [
      [160, 'command', 'npm --prefix site run build'],
      [620, 'output', 'Built 57 pages in 2.4s']
    ]
  };

  // Pluggable MockTransport matching src/webui/app.js transport seam
  let handlers = {};
  let activeTimers = [];
  let runningRecipe = null;
  let pendingConfirmResolve = null;
  let confirmSeq = 1;

  function emit(msg) {
    handlers.onMessage && handlers.onMessage(msg);
  }

  function clearTimers() {
    activeTimers.forEach(clearTimeout);
    activeTimers = [];
  }

  function finishRun(recipe, success, startMs, tasksRun) {
    const total = Date.now() - startMs;
    runningRecipe = null;
    emit({ type: 'task_complete', name: recipe, success, duration_ms: total });
    emit({ type: 'summary', recipe, tasks_run: tasksRun, tasks_failed: success ? 0 : 1, total_ms: total });
    emit({ type: 'run_state', running: false, recipe: null, active_tasks: [] });
  }

  function runSimulated(recipe, dryRun, params) {
    clearTimers();
    const startMs = Date.now();
    runningRecipe = recipe;
    emit({ type: 'run_state', running: true, recipe, started_ms: startMs, active_tasks: [recipe] });
    emit({ type: 'task_start', name: recipe, deps: [] });

    const def = DEMO_RECIPES.find(r => r.name === recipe);
    if (dryRun && def) {
      def.cmd.forEach((line, idx) => {
        activeTimers.push(setTimeout(() => {
          emit({ type: 'command', task: recipe, cmd: '[dry-run] ' + line });
        }, 120 * (idx + 1)));
      });
      activeTimers.push(setTimeout(() => finishRun(recipe, true, startMs, 1), 120 * (def.cmd.length + 2)));
      return;
    }

    const startStreaming = () => {
      const envVal = params && params.env ? params.env : 'production';
      const lines = SIM_LINES[recipe] || [[150, 'output', 'Done']];
      let maxDelay = 300;
      lines.forEach(([delay, kind, text]) => {
        maxDelay = Math.max(maxDelay, delay);
        activeTimers.push(setTimeout(() => {
          const rendered = text.replace('production', envVal);
          if (kind === 'command') emit({ type: 'command', task: recipe, cmd: rendered });
          else emit({ type: 'output', task: recipe, line: rendered, stderr: false });
        }, delay));
      });
      activeTimers.push(setTimeout(() => finishRun(recipe, true, startMs, 1), maxDelay + 260));
    };

    if (recipe === 'deploy') {
      const id = confirmSeq++;
      const envVal = params && params.env ? params.env : 'production';
      pendingConfirmResolve = (approved) => {
        pendingConfirmResolve = null;
        if (!approved) {
          emit({ type: 'output', task: recipe, line: 'Deployment cancelled by user.', stderr: true });
          finishRun(recipe, false, startMs, 1);
        } else {
          startStreaming();
        }
      };
      emit({ type: 'confirm', confirmId: id, task: recipe, message: 'Deploy release binary to ' + envVal + '?' });
      return;
    }

    startStreaming();
  }

  window.JAKE_WEBUI_TRANSPORT = {
    connect(h) {
      handlers = h;
      setTimeout(() => {
        handlers.onOpen && handlers.onOpen();
        emit({ type: 'init', path: '~/projects/myapp/Jakefile', recipes: DEMO_RECIPES });
        emit({ type: 'run_state', running: false, recipe: null, active_tasks: [] });
      }, 30);
    },
    send(payload) {
      if (payload.action === 'run') {
        runSimulated(payload.recipe, Boolean(payload.dryRun), payload.params || {});
        return true;
      }
      if (payload.action === 'confirm' && pendingConfirmResolve) {
        pendingConfirmResolve(Boolean(payload.approved));
        return true;
      }
      if (payload.action === 'stop' && runningRecipe) {
        clearTimers();
        pendingConfirmResolve = null;
        const r = runningRecipe;
        emit({ type: 'output', task: r, line: 'Execution cancelled by user.', stderr: true });
        finishRun(r, false, Date.now(), 1);
        return true;
      }
      return true;
    },
    isOpen: () => true,
  };

  // Interactive 5-step Guided Tour overlay
  window.addEventListener('DOMContentLoaded', () => {
    const headerRight = document.querySelector('.header-right');
    if (headerRight) {
      const pill = document.createElement('span');
      pill.className = 'demo-pill';
      pill.textContent = 'Demo';
      headerRight.insertBefore(pill, headerRight.firstChild);
    }

    const backdrop = document.createElement('div');
    backdrop.className = 'tour-backdrop';
    const tooltip = document.createElement('div');
    tooltip.className = 'tour-tooltip';
    const startBtn = document.createElement('button');
    startBtn.type = 'button';
    startBtn.className = 'tour-btn';
    startBtn.textContent = '? Take a Tour';
    document.body.append(backdrop, tooltip, startBtn);

    const steps = [
      { target: '#sidebar', title: 'Recipe Browser', text: 'Browse grouped recipes with counts. Click any recipe or use j / k keys to navigate.', pos: 'right' },
      { target: '#searchBox', title: 'Quick Filter', text: 'Press Ctrl+K to focus search and filter recipes by name, description, or group.', pos: 'right' },
      { target: '#detailHeader', title: 'Recipe Details & Actions', text: 'Inspect recipe metadata, fill in parameters, or launch Run / Dry Run right from the header.', pos: 'bottom' },
      { target: '#actionBar', title: 'Try Deploy or Build', text: 'Click Run (or press Enter) to stream output. Running deploy triggers an interactive @confirm dialog.', pos: 'bottom' },
      { target: '#outputHeader', title: 'Live Output Stream', text: 'Command output streams in real time with one-click Copy and Clear.', pos: 'top' }
    ];

    let stepIdx = -1;

    function endTour() {
      stepIdx = -1;
      document.querySelectorAll('.tour-highlight').forEach(el => el.classList.remove('tour-highlight'));
      backdrop.classList.remove('active');
      tooltip.style.display = 'none';
      startBtn.hidden = false;
    }

    function showStep(nextIdx) {
      document.querySelectorAll('.tour-highlight').forEach(el => el.classList.remove('tour-highlight'));
      stepIdx = nextIdx;
      if (stepIdx >= steps.length) { endTour(); return; }

      const step = steps[stepIdx];
      const el = document.querySelector(step.target);
      if (!el) { showStep(stepIdx + 1); return; }

      el.classList.add('tour-highlight');
      backdrop.classList.add('active');
      tooltip.textContent = '';

      const ind = document.createElement('div');
      ind.className = 'tour-step';
      ind.textContent = 'Step ' + (stepIdx + 1) + ' of ' + steps.length;
      const h4 = document.createElement('h4');
      h4.textContent = step.title;
      const p = document.createElement('p');
      p.textContent = step.text;
      const actions = document.createElement('div');
      actions.className = 'tour-actions';

      const skipBtn = document.createElement('button');
      skipBtn.type = 'button';
      skipBtn.className = 'btn btn-secondary';
      skipBtn.textContent = 'Skip';
      skipBtn.addEventListener('click', endTour);

      const nextBtn = document.createElement('button');
      nextBtn.type = 'button';
      nextBtn.className = 'btn btn-primary';
      nextBtn.textContent = stepIdx < steps.length - 1 ? 'Next' : 'Finish';
      nextBtn.addEventListener('click', () => showStep(stepIdx + 1));

      actions.append(skipBtn, nextBtn);
      tooltip.append(ind, h4, p, actions);
      tooltip.style.display = 'block';

      const rect = el.getBoundingClientRect();
      const tr = tooltip.getBoundingClientRect();
      let top = rect.top;
      let left = rect.right + 14;
      if (step.pos === 'bottom') {
        top = rect.bottom + 14;
        left = rect.left + (rect.width - tr.width) / 2;
      } else if (step.pos === 'top') {
        top = rect.top - tr.height - 14;
        left = rect.left + (rect.width - tr.width) / 2;
      } else {
        top = rect.top + (rect.height - tr.height) / 2;
      }
      top = Math.max(12, Math.min(top, window.innerHeight - tr.height - 12));
      left = Math.max(12, Math.min(left, window.innerWidth - tr.width - 12));
      tooltip.style.top = top + 'px';
      tooltip.style.left = left + 'px';
    }

    startBtn.addEventListener('click', () => {
      if (window.JakeWebUI && !window.JakeWebUI.getState().selected) {
        window.JakeWebUI.selectRecipe('deploy');
      }
      startBtn.hidden = true;
      showStep(0);
    });
    backdrop.addEventListener('click', endTour);
    document.addEventListener('keydown', (e) => {
      if (e.key === 'Escape' && stepIdx >= 0) endTour();
    });
  });
})();
`;

export const GET: APIRoute = () => {
  const html = fs.readFileSync(path.join(webuiDir, 'index.html'), 'utf8');
  const css = fs.readFileSync(path.join(webuiDir, 'style.css'), 'utf8');
  const js = fs.readFileSync(path.join(webuiDir, 'app.js'), 'utf8');

  const safeJs = js.replace(/<\/script>/gi, '<\\/script>');
  const safeDemoJs = demoBootstrapJs.replace(/<\/script>/gi, '<\\/script>');

  const output = html
    .replace(
      '<link rel="stylesheet" href="/style.css">',
      () => `<link rel="icon" type="image/svg+xml" href="/favicon.svg">\n<style>\n${css}\n${demoOverlayCss}\n</style>`
    )
    .replace(
      '<script src="/app.js"></script>',
      () => `<script>\n${safeDemoJs}\n</script>\n<script>\n${safeJs}\n</script>`
    );

  return new Response(output, {
    headers: { 'Content-Type': 'text/html; charset=utf-8' },
  });
};
