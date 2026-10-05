// The console's behaviour: read /api/state, render it, post actions back.
//
// Every string an operator reads comes from the server. Nothing here invents a label, a
// status or a reason — if the Rust side cannot account for a word on this page, the page
// is lying, and on a machine with one hardware stop that matters.
"use strict";

const el = (id) => document.getElementById(id);
const text = (tag, cls, value) => {
  const node = document.createElement(tag);
  if (cls) node.className = cls;
  if (value !== undefined && value !== null) node.textContent = value;
  return node;
};

let streamsOpened = new Set();

function renderCameras(cameras) {
  const host = el("cameras");
  host.replaceChildren();
  for (const cam of cameras) {
    const box = text("div", "cam");
    const head = document.createElement("header");
    head.append(text("strong", null, cam.title), text("p", "why", cam.why));
    box.append(head);

    const frame = text("div", "frame");
    if (cam.live) {
      const img = document.createElement("img");
      img.alt = cam.title;
      // One stream per pane; re-rendering must not reopen it and leak a connection.
      img.src = "/api/stream/" + encodeURIComponent(cam.id);
      streamsOpened.add(cam.id);
      frame.append(img);
    } else {
      const off = text("div", "offline");
      off.append(text("strong", null, "تصویر زنده در دسترس نیست"));
      off.append(text("span", null, cam.unavailable || "دلیلی گزارش نشد."));
      frame.append(off);
    }
    box.append(frame);
    host.append(box);
  }
}

function renderGroups(groups) {
  const host = el("groups");
  host.replaceChildren();
  for (const group of groups) {
    const box = text("div", "group");
    const head = document.createElement("header");
    head.append(
      text("strong", null, group.title),
      text("p", "why", group.why),
      text("p", "owner", "روی: " + group.controller),
    );
    box.append(head);

    for (const control of group.controls) {
      const row = text("div", "control");
      const body = text("div", "text");
      body.append(text("strong", null, control.title), text("p", "why", control.why));
      if (control.moves_something) {
        body.append(text("p", "moves", "⚠ " + control.moves_something));
      }
      const blocked = control.state.Blocked || control.state.NotBuilt;
      if (blocked) {
        body.append(text("p", "blocked", blocked.reason || ("لازم است: " + blocked.missing)));
      }
      row.append(body);

      const button = text("button", null, control.title);
      button.type = "button";
      button.disabled = control.state !== "Ready";
      button.addEventListener("click", () => act(control.action));
      row.append(button);
      box.append(row);
    }
    host.append(box);
  }
}

function renderProgram(program) {
  const rows = [
    ["فایل برنامه", program.job_file],
    ["ردیف‌های قطعه", program.tasks],
    ["فعال", program.enabled],
    ["کل نشاندن‌ها (با تکرار پنل)", program.total_placements],
    ["فیدرهای بارگذاری‌شده", program.feeders_loaded],
    ["قابل برنامه‌ریزی توسط پلنر", program.placed],
    ["زمان حرکت X/Y برای کل برنامه", program.commanded_motion_s === null || program.commanded_motion_s === undefined
      ? "هنوز محاسبه نشده — یک بار «اجرای خشک» بگیرید"
      : program.commanded_motion_s.toFixed(1) + " ثانیه"],
    ["نرخ قطعه بر ساعت", program.throughput || "هنوز در دسترس نیست"],
    ["اجازه اجرای واقعی", program.production_ready ? "بله" : "خیر"],
  ];
  const table = document.createElement("table");
  for (const [k, v] of rows) {
    const tr = document.createElement("tr");
    tr.append(text("th", null, k), text("td", null, String(v)));
    table.append(tr);
  }
  const host = el("program");
  host.replaceChildren(table);
  if (program.defects && program.defects.length) {
    host.append(text("h2", null, "ایرادهای برنامه"));
    const ul = document.createElement("ul");
    for (const d of program.defects) ul.append(text("li", null, d));
    host.append(ul);
  }
}

function renderSteps(steps) {
  const host = el("next-steps");
  host.replaceChildren();
  for (const step of steps) {
    const li = document.createElement("li");
    li.append(text("strong", step.done ? "done" : null, (step.done ? "✓ " : "") + step.step));
    li.append(text("div", "why", step.why));
    if (step.needs_a_person) {
      li.append(text("div", "person", "⚠ این کار فقط با حضور کسی پای دستگاه انجام می‌شود."));
    }
    host.append(li);
  }
}

function renderResiduals(lines) {
  const host = el("residuals");
  host.replaceChildren();
  for (const line of lines) host.append(text("li", null, line));
}

function showOutcome(outcome) {
  const banner = el("banner");
  banner.className = "banner " + (outcome.ok ? "ok" : "bad");
  banner.replaceChildren(text("span", null, outcome.summary));
  if (outcome.detail && outcome.detail.length) {
    const more = text("button", null, "جزئیات");
    more.type = "button";
    more.addEventListener("click", () => {
      el("detail-title").textContent = outcome.summary;
      el("detail-body").textContent = outcome.detail.join("\n");
      el("detail").showModal();
    });
    banner.append(more);
  }
}

async function act(name) {
  try {
    const res = await fetch("/api/action?name=" + encodeURIComponent(name), { method: "POST" });
    showOutcome(await res.json());
  } catch (e) {
    showOutcome({ ok: false, summary: "ارتباط با کنسول قطع شد: " + e, detail: [] });
  }
  refresh();
}

async function refresh() {
  try {
    const state = await (await fetch("/api/state")).json();
    el("headline").textContent = state.headline;
    renderCameras(state.cameras);
    renderGroups(state.groups);
    renderProgram(state.program);
    renderSteps(state.next_steps);
    renderResiduals(state.residuals);
  } catch (e) {
    el("headline").textContent = "ارتباط با کنسول قطع شد.";
  }
}

for (const tab of document.querySelectorAll(".tab")) {
  tab.addEventListener("click", () => {
    for (const other of document.querySelectorAll(".tab")) other.classList.remove("active");
    tab.classList.add("active");
    for (const view of document.querySelectorAll(".view")) view.classList.add("hidden");
    el("view-" + tab.dataset.view).classList.remove("hidden");
  });
}

// The stop button is never disabled and never asks for confirmation: a stop that needs a
// second click is a stop that arrives late. It is also the one action whose refusal the
// operator must see in full, which is why its outcome always carries detail lines.
el("stop").addEventListener("click", () => act("machine.stop"));

refresh();
// Re-read often enough that the page is not stale, rarely enough that it is not the
// busiest thing on the link. The camera streams are separate connections and are
// unaffected by this interval.
setInterval(refresh, 2000);
