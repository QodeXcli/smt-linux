// Real hooks for the existing Placement Studio UI
// Connects the buttons that are already in the page to the real backend.

async function startFeederTeach(feederId, nozzleId) {
  const res = await fetch('/api/feeder/teach/start', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ feeder_id: feederId, nozzle_id: nozzleId })
  });
  if (!res.ok) throw new Error('teach start failed');
  const data = await res.json();
  const el = document.getElementById('ft-result');
  if (el) el.textContent = data.message || 'Teach started';
  window._ftSession = data.session_id;
  return data;
}

async function planPath(placementCount, useAdvanced) {
  const res = await fetch('/api/path/plan', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ placement_count: placementCount, use_advanced: useAdvanced })
  });
  if (!res.ok) throw new Error('path plan failed');
  const data = await res.json();
  const t = document.getElementById('opt-travel');
  const a = document.getElementById('opt-algo');
  const s = document.getElementById('opt-status');
  if (t) t.textContent = (data.estimated_seconds || 0).toFixed(1) + ' s';
  if (a) a.textContent = data.algorithm || '—';
  if (s) s.textContent = 'Optimized';
  return data;
}

async function refreshClarity() {
  const res = await fetch('/api/clarity/status', { method: 'POST' });
  if (!res.ok) return;
  const data = await res.json();
  const el = document.getElementById('clarity-status');
  if (el) {
    el.textContent = data.acceptable
      ? `Clarity OK (${data.sharpness?.toFixed(1) ?? '—'})`
      : 'Clarity not acceptable';
    el.style.color = data.acceptable ? 'var(--ok)' : 'var(--warn)';
  }
}

async function refreshBoardMatch() {
  const res = await fetch('/api/board/match', { method: 'POST' });
  if (!res.ok) return;
  const data = await res.json();
  const el = document.getElementById('board-match-status');
  if (el) {
    el.textContent = `${data.matched ?? 0} / ${data.total ?? 0} matched`;
    el.style.color = data.acceptable ? 'var(--ok)' : 'var(--warn)';
  }
}

document.addEventListener('click', async (e) => {
  const el = e.target;
  if (el.id === 'ft-start') {
    const fid = +document.getElementById('ft-fid')?.value || 1;
    const nid = +document.getElementById('ft-nid')?.value || 1;
    try {
      await startFeederTeach(fid, nid);
    } catch {
      const resEl = document.getElementById('ft-result');
      if (resEl) resEl.textContent = 'API offline';
    }
  }
  if (el.id === 'i-runopt') {
    const count = (typeof parts !== 'undefined' && parts.length) ? parts.length : 40;
    const useAdv = document.getElementById('i-strat')?.value === 'advanced';
    try {
      await planPath(count, useAdv);
    } catch {
      const t = document.getElementById('opt-travel');
      if (t) t.textContent = 'API offline';
    }
  }
});

setInterval(() => {
  refreshClarity();
  refreshBoardMatch();
}, 8000);
