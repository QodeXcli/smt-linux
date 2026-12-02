/**
 * Job store with one-time camera verification.
 * Verified programs are saved. Same board skips re-verification.
 */
(function () {
  'use strict';

  const KEY = 'smt-job-store-v1';

  function loadStore() {
    try {
      return JSON.parse(localStorage.getItem(KEY)) || { jobs: {} };
    } catch {
      return { jobs: {} };
    }
  }

  function saveStore(store) {
    try {
      localStorage.setItem(KEY, JSON.stringify(store));
    } catch (e) {
      console.warn('job store save failed', e);
    }
  }

  function jobId(name, rows, cols) {
    return `${name}|${rows}x${cols}`;
  }

  function inject() {
    if (document.getElementById('job-store-bar')) return;

    const gate = document.getElementById('workflow-gate');
    if (!gate) return;

    const bar = document.createElement('div');
    bar.id = 'job-store-bar';
    bar.style.cssText = 'display:flex;align-items:center;gap:8px;padding:6px 18px;border-bottom:1px solid var(--border);background:var(--surface-2);font-size:11.5px;flex-wrap:wrap';
    bar.innerHTML = `
      <span class="eyebrow">Saved Jobs</span>
      <select id="job-list" style="width:auto;min-width:160px"><option value="">— select —</option></select>
      <button id="job-load">Load</button>
      <span style="margin-left:auto;display:flex;align-items:center;gap:6px">
        <label style="color:var(--muted)">Qty</label>
        <input id="job-qty" type="number" value="1" min="1" style="width:70px">
        <button id="job-run" class="primary" disabled>Run Production</button>
      </span>
    `;
    gate.after(bar);

    refreshJobList();
    document.getElementById('job-load').onclick = loadSelected;
    document.getElementById('job-run').onclick = runProduction;
    observeVerification();
  }

  function refreshJobList() {
    const store = loadStore();
    const sel = document.getElementById('job-list');
    if (!sel) return;
    const current = sel.value;
    sel.innerHTML = '<option value="">— select —</option>';
    Object.keys(store.jobs).forEach(id => {
      const j = store.jobs[id];
      const opt = document.createElement('option');
      opt.value = id;
      opt.textContent = `${j.name} (${j.rows}×${j.cols}) — verified`;
      sel.appendChild(opt);
    });
    sel.value = current;
  }

  function observeVerification() {
    const observer = new MutationObserver(() => {
      const match = document.getElementById('vf-match');
      if (match && match.textContent === 'OK' && !match.dataset.saved) {
        match.dataset.saved = '1';
        saveCurrentJob();
      }
    });
    observer.observe(document.body, { childList: true, subtree: true, characterData: true });
  }

  function saveCurrentJob() {
    const name = document.getElementById('jobname')?.textContent?.split(' · ')[0] || 'job';
    const rows = parseInt(document.querySelector('input[data-oi="rows"]')?.value) || 1;
    const cols = parseInt(document.querySelector('input[data-oi="cols"]')?.value) || 1;
    const id = jobId(name, rows, cols);

    const store = loadStore();
    store.jobs[id] = {
      name,
      rows,
      cols,
      verified: true,
      savedAt: new Date().toISOString(),
      parts: document.querySelectorAll('#tbody tr').length || 0
    };
    saveStore(store);
    refreshJobList();
    alert(`Job saved: ${name} (${rows}×${cols}). Next time, just load it — no re-verification needed.`);
  }

  function loadSelected() {
    const id = document.getElementById('job-list').value;
    if (!id) return;
    const store = loadStore();
    const job = store.jobs[id];
    if (!job) return;

    const rowsInput = document.querySelector('input[data-oi="rows"]');
    const colsInput = document.querySelector('input[data-oi="cols"]');
    if (rowsInput) rowsInput.value = job.rows;
    if (colsInput) colsInput.value = job.cols;

    document.getElementById('job-run').disabled = false;
    alert(`Loaded: ${job.name} (${job.rows}×${job.cols}). Already verified — ready to run.`);
  }

  function runProduction() {
    const qty = parseInt(document.getElementById('job-qty').value) || 1;
    const id = document.getElementById('job-list').value;
    if (!id) {
      alert('Load a verified job first.');
      return;
    }
    if (!confirm(`Run production for ${qty} boards?`)) return;
    alert(`Production started for ${qty} boards. (Backend cycle not yet wired.)`);
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', inject);
  } else {
    inject();
  }
})();
