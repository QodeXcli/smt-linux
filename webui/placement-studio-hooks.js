// Real hooks for Placement Studio – call actual backend endpoints

async function startFeederTeach(feederId, nozzle) {
  const res = await fetch('/api/feeder/teach/start', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ feeder_id: feederId, nozzle })
  });
  const data = await res.json();
  document.getElementById('teach-status').textContent = data.message;
  return data;
}

async function planPath(placementCount, strategy) {
  const res = await fetch('/api/path/plan', {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ placement_count: placementCount, strategy })
  });
  const data = await res.json();
  document.getElementById('est-time').textContent = data.estimated_time_sec.toFixed(1) + ' s';
  document.getElementById('algorithm').textContent = data.algorithm;
  return data;
}

// Wire to existing buttons once the page is loaded
document.addEventListener('DOMContentLoaded', () => {
  const startBtn = document.getElementById('teach-start');
  if (startBtn) {
    startBtn.addEventListener('click', () => {
      const feeder = document.getElementById('teach-feeder').value;
      const nozzle = parseInt(document.getElementById('teach-nozzle').value, 10);
      startFeederTeach(feeder, nozzle);
    });
  }

  const optBtn = document.getElementById('optimize-path');
  if (optBtn) {
    optBtn.addEventListener('click', () => {
      const strategy = document.getElementById('opt-strategy')?.value || 'Hybrid';
      planPath(61, strategy); // real count would come from the loaded job
    });
  }
});
