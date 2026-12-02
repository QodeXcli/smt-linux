// Tier-1 self-injecting hooks for Placement Studio
// Creates status elements dynamically — no HTML changes required.

function ensureStatusElements() {
  const top = document.querySelector('.top-in');
  if (!top) return;

  if (!document.getElementById('clarity-status')) {
    const div = document.createElement('div');
    div.id = 'clarity-status';
    div.style.cssText = 'font-family:var(--mono);font-size:11.5px;padding:4px 10px;background:var(--surface-2);border-radius:6px;';
    div.textContent = 'Clarity: --';
    top.appendChild(div);
  }

  if (!document.getElementById('board-match-status')) {
    const div = document.createElement('div');
    div.id = 'board-match-status';
    div.style.cssText = 'font-family:var(--mono);font-size:11.5px;padding:4px 10px;background:var(--surface-2);border-radius:6px;';
    div.textContent = 'Board Match: --';
    top.appendChild(div);
  }
}

async function refreshClarity() {
  ensureStatusElements();
  try {
    const res = await fetch('/api/clarity/status', { method: 'POST' });
    if (!res.ok) return;
    const data = await res.json();
    const el = document.getElementById('clarity-status');
    if (el) {
      el.textContent = data.acceptable
        ? `Clarity OK (${data.sharpness?.toFixed(1) ?? '—'})`
        : 'Clarity LOW';
      el.style.color = data.acceptable ? 'var(--ok)' : 'var(--warn)';
    }
  } catch (e) {}
}

async function refreshBoardMatch() {
  ensureStatusElements();
  try {
    const res = await fetch('/api/board/match', { method: 'POST' });
    if (!res.ok) return;
    const data = await res.json();
    const el = document.getElementById('board-match-status');
    if (el) {
      el.textContent = `Board Match: ${data.matched ?? 0}/${data.total ?? 0}`;
      el.style.color = data.acceptable ? 'var(--ok)' : 'var(--warn)';
    }
  } catch (e) {}
}

async function startFeederTeach(feederId, nozzleId) {
  const res = await fetch('/api/feeder/teach/start', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ feeder_id: feederId, nozzle_id: nozzleId })
  });
  if (!res.ok) throw new Error('teach start failed');
  return await res.json();
}

async function planPath(placementCount, useAdvanced) {
  const res = await fetch('/api/path/plan', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ placement_count: placementCount, use_advanced: useAdvanced })
  });
  if (!res.ok) throw new Error('path plan failed');
  return await res.json();
}

document.addEventListener('click', async (e) => {
  const el = e.target;
  if (el.id === 'ft-start') {
    const fid = +document.getElementById('ft-fid')?.value || 1;
    const nid = +document.getElementById('ft-nid')?.value || 1;
    try {
      const data = await startFeederTeach(fid, nid);
      const resEl = document.getElementById('ft-result');
      if (resEl) resEl.textContent = data.message || 'Teach started';
    } catch {
      const resEl = document.getElementById('ft-result');
      if (resEl) resEl.textContent = 'API offline';
    }
  }
  if (el.id === 'i-runopt') {
    const count = (typeof parts !== 'undefined' && parts.length) ? parts.length : 40;
    const useAdv = document.getElementById('i-strat')?.value === 'advanced';
    try {
      const data = await planPath(count, useAdv);
      const t = document.getElementById('opt-travel');
      const a = document.getElementById('opt-algo');
      if (t) t.textContent = (data.estimated_seconds || 0).toFixed(1) + ' s';
      if (a) a.textContent = data.algorithm || '—';
    } catch {
      const t = document.getElementById('opt-travel');
      if (t) t.textContent = 'API offline';
    }
  }
});

setInterval(() => {
  refreshClarity();
  refreshBoardMatch();
}, 5000);

console.log('Tier-1 Placement Studio hooks loaded');
