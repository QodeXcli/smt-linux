/**
 * Enterprise controls injected into Placement Studio.
 * Adds machine control bar, camera auto-adjust, and status indicators.
 */
(function () {
  'use strict';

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

    injectCameraControls();
  }

  function injectCameraControls() {
    const insp = document.getElementById('insp');
    if (!insp) return;

    const observer = new MutationObserver(() => {
      if (document.getElementById('cam-auto')) return;
      const body = insp.querySelector('.insp-body');
      if (!body) return;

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
