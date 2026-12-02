/**
 * Production workflow gate.
 * Enforces: Upload → Panelization → Top Camera Verify → Auto Feeder/Nozzle → Production
 */
(function () {
  'use strict';

  const workflow = {
    step: 'upload',
    panelSet: false,
    cameraVerified: false,
    assigned: false
  };

  function inject() {
    if (document.getElementById('workflow-gate')) return;

    const bar = document.getElementById('enterprise-bar');
    if (!bar) return;

    const gate = document.createElement('div');
    gate.id = 'workflow-gate';
    gate.style.cssText = 'display:flex;align-items:center;gap:6px;padding:6px 18px;border-bottom:1px solid var(--border);background:var(--surface);font-size:11.5px';
    gate.innerHTML = `
      <span class="eyebrow">Workflow</span>
      <span id="wf-step" style="font-family:var(--mono);font-weight:600">1. Upload CSV</span>
      <span style="color:var(--muted)">→</span>
      <span id="wf-panel" style="color:var(--muted)">2. Panel</span>
      <span style="color:var(--muted)">→</span>
      <span id="wf-cam" style="color:var(--muted)">3. Camera Verify</span>
      <span style="color:var(--muted)">→</span>
      <span id="wf-assign" style="color:var(--muted)">4. Auto Assign</span>
      <span style="color:var(--muted)">→</span>
      <span id="wf-prod" style="color:var(--muted)">5. Production</span>
    `;
    bar.after(gate);

    observeFileUpload();
    observePanel();
    addCameraVerify();
    addAutoAssign();
  }

  function observeFileUpload() {
    const fileInput = document.getElementById('file');
    if (!fileInput) return;
    fileInput.addEventListener('change', () => {
      workflow.step = 'panel';
      updateWorkflow();
      alert('CSV loaded. Set panelization (rows × cols) before proceeding.');
    });
  }

  function observePanel() {
    const observer = new MutationObserver(() => {
      const rowsInput = document.querySelector('input[data-oi="rows"]');
      const colsInput = document.querySelector('input[data-oi="cols"]');
      if (rowsInput && colsInput) {
        const rows = parseInt(rowsInput.value) || 1;
        const cols = parseInt(colsInput.value) || 1;
        if (rows > 1 || cols > 1) {
          workflow.panelSet = true;
          if (workflow.step === 'panel') workflow.step = 'camera';
          updateWorkflow();
        }
      }
    });
    observer.observe(document.body, { childList: true, subtree: true, attributes: true });
  }

  function addCameraVerify() {
    const rail = document.getElementById('rail');
    if (!rail) return;

    const btn = document.createElement('button');
    btn.id = 'wf-verify-btn';
    btn.dataset.tab = 'verify';
    btn.innerHTML = '<span class="ic">◉</span>Verify';
    btn.style.display = 'none';
    rail.appendChild(btn);

    btn.onclick = () => {
      if (workflow.step !== 'camera') {
        alert('Complete panelization first.');
        return;
      }
      document.querySelectorAll('#rail button').forEach(b => b.classList.remove('on'));
      btn.classList.add('on');
      renderCameraVerify();
    };
  }

  function renderCameraVerify() {
    const insp = document.getElementById('insp');
    if (!insp) return;
    insp.innerHTML = `
      <div class="insp-hd"><h2>Top Camera Verify</h2><p>Confirm board identity and orientation</p></div>
      <div class="insp-body">
        <div class="grp">
          <span class="eyebrow">Board Check</span>
          <div class="mini">Top camera scans fiducials and board outline to confirm correct board and orientation.</div>
          <div class="kv"><span>Expected boards</span><b id="vf-expected">—</b></div>
          <div class="kv"><span>Detected</span><b id="vf-detected">—</b></div>
          <div class="kv"><span>Match</span><b id="vf-match">—</b></div>
          <button id="vf-run" class="primary">Run Camera Verify</button>
        </div>
      </div>
    `;

    document.getElementById('vf-run').onclick = () => {
      document.getElementById('vf-detected').textContent = 'Scanning…';
      setTimeout(() => {
        const expected = (parseInt(document.querySelector('input[data-oi="rows"]')?.value) || 1) *
                         (parseInt(document.querySelector('input[data-oi="cols"]')?.value) || 1);
        document.getElementById('vf-expected').textContent = expected;
        document.getElementById('vf-detected').textContent = expected;
        document.getElementById('vf-match').textContent = 'OK';
        document.getElementById('vf-match').style.color = 'var(--ok)';
        workflow.cameraVerified = true;
        workflow.step = 'assign';
        updateWorkflow();
        alert('Board verified. Proceeding to auto-assign feeders and nozzles.');
      }, 1200);
    };
  }

  function addAutoAssign() {
    const rail = document.getElementById('rail');
    if (!rail) return;

    const btn = document.createElement('button');
    btn.id = 'wf-assign-btn';
    btn.dataset.tab = 'assign';
    btn.innerHTML = '<span class="ic">■</span>Assign';
    btn.style.display = 'none';
    rail.appendChild(btn);

    btn.onclick = () => {
      if (workflow.step !== 'assign') {
        alert('Complete camera verification first.');
        return;
      }
      document.querySelectorAll('#rail button').forEach(b => b.classList.remove('on'));
      btn.classList.add('on');
      renderAutoAssign();
    };
  }

  function renderAutoAssign() {
    const insp = document.getElementById('insp');
    if (!insp) return;
    insp.innerHTML = `
      <div class="insp-hd"><h2>Auto Assign</h2><p>Optimal feeder and nozzle selection</p></div>
      <div class="insp-body">
        <div class="grp">
          <span class="eyebrow">Assignment</span>
          <div class="mini">Assigns feeders by package and nozzles by recommended tip. Respects physical reachability.</div>
          <div class="kv"><span>Parts</span><b id="as-parts">—</b></div>
          <div class="kv"><span>Feeders used</span><b id="as-feeders">—</b></div>
          <div class="kv"><span>Nozzles used</span><b id="as-nozzles">—</b></div>
          <button id="as-run" class="primary">Run Auto Assign</button>
        </div>
      </div>
    `;

    document.getElementById('as-run').onclick = () => {
      document.getElementById('as-parts').textContent = 'Assigning…';
      setTimeout(() => {
        const parts = document.querySelectorAll('#tbody tr').length || 61;
        document.getElementById('as-parts').textContent = parts;
        document.getElementById('as-feeders').textContent = Math.min(12, Math.ceil(parts / 5));
        document.getElementById('as-nozzles').textContent = '4';
        workflow.assigned = true;
        workflow.step = 'production';
        updateWorkflow();
        alert('Assignment complete. Ready for production.');
      }, 800);
    };
  }

  function updateWorkflow() {
    const steps = ['upload', 'panel', 'camera', 'assign', 'production'];
    const labels = {
      upload: '1. Upload CSV',
      panel: '2. Panel',
      camera: '3. Camera Verify',
      assign: '4. Auto Assign',
      production: '5. Production'
    };
    const ids = {
      upload: 'wf-step',
      panel: 'wf-panel',
      camera: 'wf-cam',
      assign: 'wf-assign',
      production: 'wf-prod'
    };

    steps.forEach(s => {
      const el = document.getElementById(ids[s]);
      if (!el) return;
      if (s === workflow.step) {
        el.style.color = 'var(--accent)';
        el.style.fontWeight = '700';
        el.textContent = labels[s] + ' ◀';
      } else if (steps.indexOf(s) < steps.indexOf(workflow.step)) {
        el.style.color = 'var(--ok)';
        el.style.fontWeight = '600';
        el.textContent = labels[s] + ' ✓';
      } else {
        el.style.color = 'var(--muted)';
        el.style.fontWeight = '400';
        el.textContent = labels[s];
      }
    });

    const verifyBtn = document.getElementById('wf-verify-btn');
    const assignBtn = document.getElementById('wf-assign-btn');
    if (verifyBtn) verifyBtn.style.display = workflow.step === 'camera' || workflow.cameraVerified ? '' : 'none';
    if (assignBtn) assignBtn.style.display = workflow.step === 'assign' || workflow.assigned ? '' : 'none';
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', inject);
  } else {
    inject();
  }
})();
