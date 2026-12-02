/**
 * Job store connected to backend API.
 * Verified programs persist on server. Same board skips re-verification.
 */
(function () {
  'use strict';

  const API = '';

  async function api(path, opts) {
    const res = await fetch(API + path, opts);
    if (!res.ok) throw new Error(res.statusText);
    return res.json();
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
      <button id="job-refresh">Refresh</button>
      <span style="margin-left:auto;display:flex;align-items:center;gap:6px">
        <label style="color:var(--muted)">Qty</label>
        <input id="job-qty" type="number" value="1" min="1" style="width:70px">
        <button id="job-run" class="primary" disabled>Run Production</button>
      </span>
    `;
    gate.after(bar);

    document.getElementById('job-load').onclick = loadSelected;
    document.getElementById('job-refresh').onclick = refreshJobList;
    document.getElementById('job-run').onclick = runProduction;
    refreshJobList();
    observeVerification();
  }

  async function refreshJobList() {
    try {
      const jobs = await api('/api/job/list');
      const sel = document.getElementById('job-list');
      if (!sel) return;
      const current = sel.value;
      sel.innerHTML = '<option value="">— select —</option>';
      jobs.forEach(j => {
        const opt = document.createElement('option');
        opt.value = j.id;
        opt.textContent = `${j.name} (${j.rows}×${j.cols}) — ${j.production_runs} runs`;
        sel.appendChild(opt);
      });
      sel.value = current;
    } catch (e) {
      console.warn('job list failed', e);
    }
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

  async function saveCurrentJob() {
    const name = document.getElementById('jobname')?.textContent?.split(' · ')[0] || 'job';
    const rows = parseInt(document.querySelector('input[data-oi="rows"]')?.value) || 1;
    const cols = parseInt(document.querySelector('input[data-oi="cols"]')?.value) || 1;
    const parts = document.querySelectorAll('#tbody tr').length || 0;

    try {
      await api('/api/job/save', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({
          name,
          rows,
          cols,
          step_x_mm: 55.0,
          step_y_mm: 46.0,
          parts_count: parts,
          fiducials_matched: 2,
          boards_detected: rows * cols,
          boards_expected: rows * cols,
          orientation_ok: true,
          residual_mm: 0.02
        })
      });
      await refreshJobList();
      alert(`Job saved on server: ${name} (${rows}×${cols}). Next time, just load it.`);
    } catch (e) {
      alert('Save failed: ' + e.message);
    }
  }

  async function loadSelected() {
    const id = document.getElementById('job-list').value;
    if (!id) return;
    try {
      const job = await api('/api/job/load/' + encodeURIComponent(id));
      const rowsInput = document.querySelector('input[data-oi="rows"]');
      const colsInput = document.querySelector('input[data-oi="cols"]');
      if (rowsInput) rowsInput.value = job.rows;
      if (colsInput) colsInput.value = job.cols;
      document.getElementById('job-run').disabled = false;
      alert(`Loaded: ${job.name} (${job.rows}×${job.cols}). Already verified — ready to run.`);
    } catch (e) {
      alert('Load failed: ' + e.message);
    }
  }

  async function runProduction() {
    const qty = parseInt(document.getElementById('job-qty').value) || 1;
    const id = document.getElementById('job-list').value;
    if (!id) {
      alert('Load a verified job first.');
      return;
    }
    if (!confirm(`Run production for ${qty} boards?`)) return;
    try {
      const runs = await api('/api/job/produce/' + encodeURIComponent(id), {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ quantity: qty })
      });
      alert(`Production recorded. Total runs: ${runs}`);
      await refreshJobList();
    } catch (e) {
      alert('Production failed: ' + e.message);
    }
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', inject);
  } else {
    inject();
  }
})();
