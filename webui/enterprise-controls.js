/**
 * Enterprise controls injected into Placement Studio.
 * Machine controls removed until wired to real supervisor.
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
      <span class="eyebrow" style="margin-right:4px">Status</span>
      <span id="m-status" style="font-family:var(--mono);font-weight:600;color:var(--muted)">API offline</span>
      <span id="m-oee" style="color:var(--muted)">OEE —</span>
      <span id="m-alerts" style="color:var(--warn)">— alerts</span>
      <span style="margin-left:auto;font-size:11px;color:var(--muted)">Machine controls require connected supervisor</span>
    `;

    header.after(bar);

    injectEnterpriseTab();
    injectCameraControls();
    checkApi();
  }

  async function checkApi() {
    try {
      const res = await fetch('/api/job/list');
      if (res.ok) {
        document.getElementById('m-status').textContent = 'API online';
        document.getElementById('m-status').style.color = 'var(--ok)';
      }
    } catch {
      document.getElementById('m-status').textContent = 'API offline';
    }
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

  async function renderEnterpriseInsp() {
    const insp = document.getElementById('insp');
    if (!insp) return;

    insp.innerHTML = `
      <div class="insp-hd"><h2>Enterprise</h2><p>Backend module status</p></div>
      <div class="insp-body">
        <div class="grp">
          <span class="eyebrow">API</span>
          <div class="kv"><span>Status</span><b id="ent-api">checking…</b></div>
        </div>
        <div class="grp">
          <span class="eyebrow">Jobs</span>
          <div class="kv"><span>Saved</span><b id="ent-jobs">—</b></div>
        </div>
        <div class="grp">
          <span class="eyebrow">Note</span>
          <div class="mini">Traceability, Remaining Counter, Nozzle Health, M2M, Line Monitor, Dashboard exist in backend but are not yet exposed via API.</div>
        </div>
      </div>
    `;

    try {
      const res = await fetch('/api/job/list');
      if (res.ok) {
        const jobs = await res.json();
        document.getElementById('ent-api').textContent = 'online';
        document.getElementById('ent-api').style.color = 'var(--ok)';
        document.getElementById('ent-jobs').textContent = jobs.length;
      } else {
        document.getElementById('ent-api').textContent = 'error';
        document.getElementById('ent-api').style.color = 'var(--warn)';
      }
    } catch {
      document.getElementById('ent-api').textContent = 'offline';
      document.getElementById('ent-api').style.color = 'var(--warn)';
    }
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
        <div class="mini">Auto-adjust requires connected camera service.</div>
        <div class="kv"><span>Status</span><b id="cam-status">not connected</b></div>
      `;
      body.prepend(grp);
    });
    observer.observe(insp, { childList: true, subtree: true });
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', inject);
  } else {
    inject();
  }
})();
