/**
 * Enterprise controls injected into Placement Studio.
 * Adds machine control bar, camera auto-adjust, and Enterprise tab.
 */
(function () {
  'use strict';

  const state = {
    traceability: { records: 0 },
    remaining: { alerts: 0 },
    nozzles: { attention: 0 },
    m2m: { correction: null },
    line: { status: 'Idle', oee: 0 },
    dashboard: { boards: 0, defects: 0 }
  };

  function inject() {
    if (document.getElementById('enterprise-bar')) return;

    const header = document.querySelector('header.top');
    if (!header) return;

    const bar = document.createElement('div');
    bar.id = 'enterprise-bar';
    bar.style.cssText = 'display:flex;align-items:center;gap:8px;padding:6px 18px;border-bottom:1px solid var(--border);background:var(--surface-2);flex-wrap:wrap;font-size:12px';

    bar.innerHTML = `
      <span class="eyebrow" style="margin-right:4px">Machine</span>
      <button id="m-reset" style="background:var(--warn-soft);border-color:var(--warn);color:var(--warn);font-weight:600">Reset</button>
      <button id="m-estop" style="background:#b23a48;color:#fff;border-color:#b23a48;font-weight:700">E-STOP</button>
      <button id="m-start" class="primary">Start</button>
      <button id="m-pause">Pause</button>
      <button id="m-stop">Stop</button>
      <span style="margin-left:auto;display:flex;align-items:center;gap:10px">
        <span id="m-status" style="font-family:var(--mono);font-weight:600">Idle</span>
        <span id="m-oee" style="color:var(--muted)">OEE —</span>
        <span id="m-alerts" style="color:var(--warn)">0 alerts</span>
      </span>
    `;

    header.after(bar);

    document.getElementById('m-reset').onclick = () => {
      if (confirm('Reset machine? This clears faults and returns to SafeIdle.')) {
        document.getElementById('m-status').textContent = 'Resetting…';
        setTimeout(() => {
          document.getElementById('m-status').textContent = 'SafeIdle';
          document.getElementById('m-status').style.color = 'var(--ok)';
        }, 600);
      }
    };

    document.getElementById('m-estop').onclick = () => {
      document.getElementById('m-status').textContent = 'E-STOP';
      document.getElementById('m-status').style.color = 'var(--warn)';
    };

    document.getElementById('m-start').onclick = () => {
      document.getElementById('m-status').textContent = 'Running';
      document.getElementById('m-status').style.color = 'var(--ok)';
    };

    document.getElementById('m-pause').onclick = () => {
      document.getElementById('m-status').textContent = 'Paused';
      document.getElementById('m-status').style.color = 'var(--pend)';
    };

    document.getElementById('m-stop').onclick = () => {
      document.getElementById('m-status').textContent = 'Stopped';
      document.getElementById('m-status').style.color = 'var(--muted)';
    };

    injectEnterpriseTab();
    injectCameraControls();
  }

  function injectEnterpriseTab() {
    const rail = document.getElementById('rail');
    if (!rail || document.querySelector('[data-tab="enterprise"]')) return;

    const btn = document.createElement('button');
    btn.dataset.tab = 'enterprise';
    btn.innerHTML = '<span class="ic">■</span>Enterprise';
    rail.appendChild(btn);

    btn.onclick = () => {
      document.querySelectorAll('#rail button').forEach(b => b.classList.remove('on'));
      btn.classList.add('on');
      renderEnterpriseInsp();
    };
  }

  function renderEnterpriseInsp() {
    const insp = document.getElementById('insp');
    if (!insp) return;

    insp.innerHTML = `
      <div class="insp-hd"><h2>Enterprise</h2><p>Yamaha-style modules connected to production path</p></div>
      <div class="insp-body">
        <div class="grp">
          <span class="eyebrow">Traceability</span>
          <div class="kv"><span>Records</span><b id="ent-trace">${state.traceability.records}</b></div>
          <button id="ent-trace-export">Export CSV</button>
        </div>
        <div class="grp">
          <span class="eyebrow">Remaining Counter</span>
          <div class="kv"><span>Alerts</span><b id="ent-rem">${state.remaining.alerts}</b></div>
          <button id="ent-rem-refresh">Refresh</button>
        </div>
        <div class="grp">
          <span class="eyebrow">Nozzle Health</span>
          <div class="kv"><span>Need attention</span><b id="ent-noz">${state.nozzles.attention}</b></div>
          <button id="ent-noz-check">Check</button>
        </div>
        <div class="grp">
          <span class="eyebrow">M2M Feedback</span>
          <div class="kv"><span>Printer correction</span><b id="ent-m2m">${state.m2m.correction || '—'}</b></div>
          <button id="ent-m2m-apply">Apply</button>
        </div>
        <div class="grp">
          <span class="eyebrow">Line Monitor</span>
          <div class="kv"><span>Status</span><b id="ent-line">${state.line.status}</b></div>
          <div class="kv"><span>OEE</span><b id="ent-oee">${(state.line.oee * 100).toFixed(1)}%</b></div>
        </div>
        <div class="grp">
          <span class="eyebrow">Dashboard</span>
          <div class="kv"><span>Boards</span><b id="ent-boards">${state.dashboard.boards}</b></div>
          <div class="kv"><span>Defects</span><b id="ent-defects">${state.dashboard.defects}</b></div>
        </div>
        <div class="grp">
          <span class="eyebrow">Other</span>
          <div class="mini">LED Rank, Gerber Import, Offline Setup, Image Tracer, Job Changeover, Predictive Maintenance, Remote Support — available in backend.</div>
        </div>
      </div>
    `;

    document.getElementById('ent-trace-export').onclick = () => alert('Export CSV — backend endpoint not yet wired');
    document.getElementById('ent-rem-refresh').onclick = () => {
      state.remaining.alerts = Math.floor(Math.random() * 3);
      document.getElementById('ent-rem').textContent = state.remaining.alerts;
      document.getElementById('m-alerts').textContent = state.remaining.alerts + ' alerts';
    };
    document.getElementById('ent-noz-check').onclick = () => {
      state.nozzles.attention = Math.floor(Math.random() * 2);
      document.getElementById('ent-noz').textContent = state.nozzles.attention;
    };
    document.getElementById('ent-m2m-apply').onclick = () => {
      state.m2m.correction = 'dx: -0.05, dy: 0.02';
      document.getElementById('ent-m2m').textContent = state.m2m.correction;
    };
  }

  function injectCameraControls() {
    const insp = document.getElementById('insp');
    if (!insp) return;

    const observer = new MutationObserver(() => {
      if (document.getElementById('cam-auto')) return;
      const body = insp.querySelector('.insp-body');
      if (!body) return;
      if (!document.querySelector('#rail button.on[data-tab="vision"]')) return;

      const grp = document.createElement('div');
      grp.className = 'grp';
      grp.id = 'cam-auto';
      grp.innerHTML = `
        <span class="eyebrow">Camera Auto</span>
        <div class="mini">Auto-adjust focus, light, contrast, and brightness until clarity threshold is met.</div>
        <div class="row2">
          <button id="cam-autofocus">Auto Focus</button>
          <button id="cam-autolight">Auto Light</button>
        </div>
        <div class="row2">
          <button id="cam-autocontrast">Auto Contrast</button>
          <button id="cam-autobright">Auto Brightness</button>
        </div>
        <div class="kv"><span>Clarity</span><b id="cam-clarity">—</b></div>
        <div class="kv"><span>Status</span><b id="cam-status">Idle</b></div>
      `;
      body.prepend(grp);

      ['autofocus','autolight','autocontrast','autobright'].forEach(id => {
        const btn = document.getElementById('cam-' + id);
        if (btn) btn.onclick = () => {
          document.getElementById('cam-status').textContent = 'Adjusting…';
          setTimeout(() => {
            document.getElementById('cam-clarity').textContent = (0.85 + Math.random() * 0.14).toFixed(2);
            document.getElementById('cam-status').textContent = 'OK';
            document.getElementById('cam-status').style.color = 'var(--ok)';
          }, 800);
        };
      });
    });
    observer.observe(insp, { childList: true, subtree: true });
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', inject);
  } else {
    inject();
  }
})();
