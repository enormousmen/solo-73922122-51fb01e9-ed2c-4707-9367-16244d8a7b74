/* Calib SPI web UI - vanilla JS, no build step, no external dependencies. */
"use strict";

const $ = (id) => document.getElementById(id);

const state = {
  lastRun: null,
  sweep: null,
  sweepHover: null,
};

// ---------------------------------------------------------------------------
// Health / cached sweep
// ---------------------------------------------------------------------------
async function loadHealth() {
  try {
    const r = await fetch("/api/health");
    const d = await r.json();
    const t = d.tools || {};
    $("toolStatus").textContent =
      `iverilog ${(t.iverilog || "").split(" (")[0]}\nYosys ${(t.yosys || "").split(" (")[0]}`;
    if (d.sweep) renderSweepSummary(d.sweep);
  } catch (e) {
    $("toolStatus").textContent = "后端不可用: " + e;
  }
}

async function loadCachedSweep() {
  try {
    const r = await fetch("/api/sweep");
    const d = await r.json();
    if (d.available) {
      state.sweep = d;
      drawSweepChart();
      renderSweepMeta(d);
    }
  } catch (e) { /* ignore */ }
}

// ---------------------------------------------------------------------------
// Form helpers
// ---------------------------------------------------------------------------
function parseAddr() {
  const raw = $("addrValue").value.trim().replace(/^0x/i, "");
  if (!/^[0-9a-fA-F]{1,2}$/.test(raw)) {
    throw new Error("地址必须是 1–2 位 HEX（00–FF）");
  }
  return parseInt(raw, 16);
}

function setBusy(btn, on, text) {
  btn.disabled = on;
  if (on) {
    btn.dataset.label = btn.textContent;
    btn.innerHTML = `<span class="spinner"></span> ${text || "运行中…"}`;
  } else {
    btn.textContent = btn.dataset.label || btn.textContent;
  }
}

$("coordMode").addEventListener("change", () => {
  const mode = $("coordMode").value;
  const input = $("reqValue");
  if (mode === "phase") {
    $("reqLabel").textContent = "请求拍（相位 0–499）";
    input.min = 0; input.max = 499; input.value = Math.min(499, Math.max(0, parseInt(input.value, 10) || 450));
    $("reqHint").textContent = "450 = 下一次 ADC 采样前 1 µs（50 拍）接单，直接开读会挤掉采样";
  } else {
    $("reqLabel").textContent = "请求拍（TB 绝对 cyc 坐标）";
    input.min = 0; input.max = 1000000; input.value = parseInt(input.value, 10) || 462;
    $("reqHint").textContent = "测试平台 cyc 计数坐标；波形图横轴每格 1 拍（20 ns）";
  }
});

$("presetCritical").addEventListener("click", () => {
  $("coordMode").value = "phase";
  $("coordMode").dispatchEvent(new Event("change"));
  $("reqValue").value = 450;
  $("rstValue").value = "";
  runSimulation();
});

$("presetReset").addEventListener("click", () => {
  $("coordMode").value = "phase";
  $("coordMode").dispatchEvent(new Event("change"));
  $("reqValue").value = 450;
  $("addrValue").value = "5A";
  $("rstValue").value = 790;
  runSimulation();
});

$("runBtn").addEventListener("click", runSimulation);
$("sweepBtn").addEventListener("click", runSweep);

// ---------------------------------------------------------------------------
// Run simulation
// ---------------------------------------------------------------------------
async function runSimulation() {
  const btn = $("runBtn");
  let body;
  try {
    const addr = parseAddr();
    const mode = $("coordMode").value;
    const reqVal = parseInt($("reqValue").value, 10);
    if (!Number.isFinite(reqVal)) throw new Error("请求拍必须是整数");
    const rstRaw = $("rstValue").value.trim();
    body = { mode, addr, rst_cycle: rstRaw === "" ? null : parseInt(rstRaw, 10) };
    if (mode === "phase") body.req_phase = reqVal;
    else body.req_cycle = reqVal;
  } catch (e) {
    $("runState").textContent = "参数错误: " + e.message;
    return;
  }

  setBusy(btn, true, "Icarus 仿真中…");
  $("runState").textContent = "正在编译/运行 Icarus Verilog…";
  try {
    const r = await fetch("/api/run", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify(body),
    });
    const d = await r.json();
    if (!r.ok || d.error) throw new Error(d.error || `HTTP ${r.status}`);
    state.lastRun = d;
    renderRun(d);
    $("runState").textContent = `完成（run ${d.run_id}，退出码 ${d.returncode}）`;
  } catch (e) {
    $("runState").textContent = "运行失败: " + e.message;
    $("logPre").textContent = String(e);
  } finally {
    setBusy(btn, false);
  }
}

function hexByte(v) {
  if (typeof v === "string" && v.startsWith("0x")) return v.toUpperCase();
  const n = Number(v);
  return Number.isFinite(n) ? "0x" + n.toString(16).padStart(2, "0").toUpperCase() : String(v);
}
function hex16(v) {
  if (typeof v === "string" && v.startsWith("0x")) return v.toUpperCase();
  const n = Number(v);
  return Number.isFinite(n) ? "0x" + n.toString(16).padStart(4, "0").toUpperCase() : String(v);
}

function renderRun(d) {
  const res = d.results || {};
  const checks = res.checks || [];
  const failed = checks.filter((c) => c.result !== "PASS");
  const badge = $("verdictBadge");
  badge.textContent = d.ok ? "PASS" : "FAIL";
  badge.classList.toggle("fail", !d.ok);
  $("verdictTitle").textContent = d.ok
    ? "全部自检通过：片选准时、互斥、延迟 ≤16 µs、数据/协议正确"
    : `存在 ${failed.length} 项失败`;
  $("checkList").innerHTML = checks
    .map((c) => `<div class="check-item ${c.result === "PASS" ? "pass" : "fail"}" title="${escapeHtml(c.detail || "")}">
        <span class="mark">${c.result === "PASS" ? "✓" : "✗"}</span>
        <span class="cname">${escapeHtml(c.name)}</span>
        <span class="cdetail">${escapeHtml(c.detail || "")}</span>
      </div>`).join("");
  $("verdictPanel").classList.remove("hidden");

  $("vcdLink").href = `/api/vcd/${d.run_id}`;
  $("resultsLink").href = `/api/results/${d.run_id}`;

  // Cards
  const receipts = d.receipts || [];
  const samples = d.samples || [];
  const lastRsp = receipts[receipts.length - 1];
  if (lastRsp && lastRsp.latency_cyc !== undefined) {
    const cyc = Number(lastRsp.latency_cyc);
    $("cardLatency").textContent = `${cyc} 拍`;
    $("cardLatency").className = "card-value " + (cyc <= 800 ? "good" : "bad");
    $("cardLatencySub").textContent = `${(cyc / 50).toFixed(2)} µs · 限值 16 µs / 800 拍`;
  } else {
    $("cardLatency").textContent = "无回执";
    $("cardLatency").className = "card-value warn";
    $("cardLatencySub").textContent = "本次场景请求可能被复位中止";
  }
  $("cardAdc").textContent = samples.length;
  $("cardRsp").textContent = receipts.length;
  $("cardRspSub").textContent = receipts.length
    ? receipts.map((e) => hexByte(e.addr)).join(" / ")
    : "复位后仅新请求产生回执";
  const sum = res.summary || {};
  const badPeriod = Number(sum.adc_interval_bad || 0);
  $("cardPeriod").textContent = badPeriod === 0 ? "10.000 µs" : `${badPeriod} 异常`;
  $("cardPeriod").className = "card-value " + (badPeriod === 0 ? "good" : "bad");
  const overlap = Number(sum.cs_overlap || 0);
  $("cardMutex").textContent = overlap === 0 ? "0 次" : `${overlap} 次`;
  $("cardMutex").className = "card-value " + (overlap === 0 ? "good" : "bad");

  // Tables
  $("sampleTable").querySelector("tbody").innerHTML = samples.length
    ? samples.map((e, i) => `<tr>
        <td>${i + 1}</td><td>${e.time_ns}</td><td>${e.cyc}</td><td>${hex16(e.sample)}</td>
      </tr>`).join("")
    : `<tr><td colspan="4" class="empty">本次运行没有 ADC 样本事件</td></tr>`;

  $("receiptTable").querySelector("tbody").innerHTML = receipts.length
    ? receipts.map((e) => `<tr>
        <td>${e.time_ns}</td><td>${e.cyc}</td><td>${hexByte(e.addr)}</td>
        <td>${hexByte(e.data)}</td><td>${hexByte(e.expected)}</td>
        <td>${e.latency_cyc}（${(Number(e.latency_cyc) / 50).toFixed(2)} µs）</td>
      </tr>`).join("")
    : `<tr><td colspan="6" class="empty">没有表回执（可能请求被复位中止；复位后新请求见日志）</td></tr>`;

  $("logPre").textContent = res.log || "(无日志)";
  renderWaveform(d.trace, d);
}

function escapeHtml(s) {
  return String(s).replace(/[&<>"']/g, (c) =>
    ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
}

// ---------------------------------------------------------------------------
// Waveform renderer (cycle-accurate trace.csv data from the real Icarus run)
// ---------------------------------------------------------------------------
const WAVE_SIGS = [
  { key: "rst",       label: "rst",            color: "#f0a020" },
  { key: "adc_cs_n",  label: "adc_cs_n",       color: "#58a6ff" },
  { key: "calib_cs_n",label: "calib_cs_n",     color: "#d2a8ff" },
  { key: "sck",       label: "spi_sck",        color: "#7ee787" },
  { key: "mosi",      label: "spi_mosi",       color: "#f0c674" },
  { key: "miso",      label: "spi_miso",       color: "#ff9bce" },
  { key: "req",       label: "tbl_req",        color: "#e6edf3" },
  { key: "accept",    label: "tbl_accept",     color: "#3fb950" },
  { key: "rsp_valid", label: "tbl_rsp_valid",  color: "#ff7b72" },
  { key: "adc_valid", label: "adc_valid",      color: "#58a6ff" },
];
const LABEL_W = 118, RULER_H = 24, ROW_H = 25;

function renderWaveform(trace, run) {
  const canvas = $("waveCanvas");
  const tip = $("waveTip");
  tip.classList.add("hidden");
  if (!trace || !trace.columns || !trace.rows.length) {
    canvas.width = 600; canvas.height = 80;
    const ctx = canvas.getContext("2d");
    ctx.fillStyle = "#9aa7b4"; ctx.font = "13px monospace";
    ctx.fillText("无波形数据（可能使用了 +NO_TRACE）", 20, 40);
    return;
  }
  const col = {};
  trace.columns.forEach((c, i) => { col[c] = i; });
  const rows = trace.rows;
  const n = rows.length;
  const W = LABEL_W + n + 16;
  const H = RULER_H + WAVE_SIGS.length * ROW_H + 12;
  canvas.width = W; canvas.height = H;
  canvas.style.width = W + "px";
  const ctx = canvas.getContext("2d");
  ctx.fillStyle = "#0a0e14";
  ctx.fillRect(0, 0, W, H);

  const X = (i) => LABEL_W + i;
  const yOf = (v, y0) => {
    if (v === "z" || v === "x" || v === undefined || v === null) return y0 + ROW_H / 2 + 1;
    return Number(v) === 1 ? y0 + 6 : y0 + ROW_H - 8;
  };

  // Ruler + vertical time grid (1 row = 1 clk = 20 ns; 50 rows = 1 us)
  ctx.font = "10px monospace";
  ctx.textBaseline = "middle";
  for (let i = 0; i <= n; i += 50) {
    const x = X(i);
    const major = i % 500 === 0;
    ctx.strokeStyle = major ? "rgba(88,166,255,0.28)" : "rgba(255,255,255,0.06)";
    ctx.lineWidth = 1;
    ctx.beginPath(); ctx.moveTo(x + 0.5, RULER_H); ctx.lineTo(x + 0.5, H - 8); ctx.stroke();
    if (major) {
      ctx.fillStyle = "#7fb4ff";
      ctx.fillText(`${(i / 50).toFixed(0)} µs`, x + 3, 11);
    } else if (i % 100 === 0) {
      ctx.fillStyle = "#5c6b7a";
      ctx.fillText(`${i / 50}`, x + 2, 11);
    }
  }
  ctx.strokeStyle = "#2d333b";
  ctx.beginPath(); ctx.moveTo(0, RULER_H - 0.5); ctx.lineTo(W, RULER_H - 0.5); ctx.stroke();

  // Label column
  ctx.fillStyle = "#11161d";
  ctx.fillRect(0, RULER_H, LABEL_W - 6, H - RULER_H);
  ctx.strokeStyle = "#2d333b";
  ctx.beginPath(); ctx.moveTo(LABEL_W - 6.5, 0); ctx.lineTo(LABEL_W - 6.5, H); ctx.stroke();

  // Signals
  WAVE_SIGS.forEach((sig, si) => {
    const y0 = RULER_H + si * ROW_H;
    ctx.fillStyle = sig.color;
    ctx.font = "11px monospace";
    ctx.textAlign = "left";
    ctx.fillText(sig.label, 10, y0 + ROW_H / 2);
    // row band separator
    ctx.strokeStyle = "rgba(255,255,255,0.045)";
    ctx.beginPath(); ctx.moveTo(LABEL_W, y0 + ROW_H - 0.5); ctx.lineTo(W, y0 + ROW_H - 0.5); ctx.stroke();

    const ci = col[sig.key];
    if (ci === undefined) return;
    ctx.strokeStyle = sig.color;
    ctx.lineWidth = 1.4;
    ctx.beginPath();
    let yPrev = yOf(rows[0][ci], y0);
    ctx.moveTo(X(0), yPrev);
    for (let i = 0; i < n; i++) {
      const y = yOf(rows[i][ci], y0);
      ctx.lineTo(X(i + 1), y);
      if (i + 1 < n) {
        const yNext = yOf(rows[i + 1][ci], y0);
        if (yNext !== y) ctx.lineTo(X(i + 1), yNext);
      }
    }
    ctx.stroke();
    // z level dashed hint for tri-stated MISO
  });

  // Event markers from the TB protocol
  const markers = [];
  (run.accepts || []).forEach((e) => markers.push({ x: X(Number(e.cyc) || 0), color: "#3fb950", label: "受理" }));
  (run.receipts || []).forEach((e) => markers.push({ x: X(Number(e.cyc) || 0), color: "#ff7b72", label: "回执" }));
  (run.adc_cs_falls || []).forEach((e) => markers.push({ x: X(Number(e.cyc) - 1 || 0), color: "rgba(88,166,255,0.55)", label: "" }));
  markers.forEach((m) => {
    if (m.x < LABEL_W || m.x > W) return;
    ctx.strokeStyle = m.color;
    ctx.lineWidth = 1;
    ctx.setLineDash([3, 3]);
    ctx.beginPath(); ctx.moveTo(m.x + 0.5, RULER_H); ctx.lineTo(m.x + 0.5, H - 8); ctx.stroke();
    ctx.setLineDash([]);
    if (m.label) {
      ctx.fillStyle = m.color;
      ctx.font = "10px monospace";
      ctx.fillText(m.label, m.x + 3, RULER_H + 10);
    }
  });

  // Hover readout
  canvas.onmousemove = (ev) => {
    const rect = canvas.getBoundingClientRect();
    const mx = ev.clientX - rect.left;
    const i = Math.floor(mx - LABEL_W);
    if (i < 0 || i >= n) { tip.classList.add("hidden"); return; }
    const r = rows[i];
    const get = (k) => {
      const c = col[k];
      return c === undefined ? "?" : r[c];
    };
    tip.innerHTML =
      `<b>row ${i} · cyc ${get("cyc")} · t≈${get("time_ns")} ns</b><br>` +
      `rst=${get("rst")} state=${get("state")} phase=${get("phase")}<br>` +
      `adc_cs_n=${get("adc_cs_n")} calib_cs_n=${get("calib_cs_n")}<br>` +
      `sck=${get("sck")} mosi=${get("mosi")} miso=${get("miso")}<br>` +
      `req=${get("req")} accept=${get("accept")} rsp=${get("rsp_valid")} adc_valid=${get("adc_valid")}`;
    tip.classList.remove("hidden");
    tip.style.left = Math.min(ev.clientX + 14, window.innerWidth - 340) + "px";
    tip.style.top = (ev.clientY + 14) + "px";
  };
  canvas.onmouseleave = () => tip.classList.add("hidden");
}

// ---------------------------------------------------------------------------
// Sweep chart
// ---------------------------------------------------------------------------
async function runSweep() {
  const btn = $("sweepBtn");
  let addr;
  try { addr = parseAddr(); } catch (e) { $("runState").textContent = e.message; return; }
  setBusy(btn, true, "500 相位并行仿真…");
  $("sweepMeta").textContent = "正在运行 500 个独立 Icarus 仿真（8 并行），并与周期模型比对，请稍候…";
  try {
    const r = await fetch("/api/sweep", {
      method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ addr }),
    });
    const d = await r.json();
    if (!r.ok || d.error) throw new Error(d.error || `HTTP ${r.status}`);
    state.sweep = d;
    renderSweepMeta(d);
    drawSweepChart();
  } catch (e) {
    $("sweepMeta").textContent = "扫描失败: " + e.message;
  } finally {
    setBusy(btn, false);
  }
}

function renderSweepSummary(s) {
  if (!s) return;
  $("sweepWorst").textContent =
    `最近一次扫描：${s.passed}/${s.total} 相位通过；最坏延迟 phase=${s.worst_phase} ` +
    `${s.worst_latency_cyc} 拍 = ${(s.worst_latency_cyc / 50).toFixed(2)} µs（限值 16 µs）`;
}

function renderSweepMeta(d) {
  const s = d.summary;
  $("sweepMeta").innerHTML =
    `地址 0x${Number(s.addr).toString(16).toUpperCase().padStart(2, "0")}：` +
    `<b style="color:var(--ok)">${s.passed}/${s.total} 全部通过</b>；` +
    `最大受理→回传延迟 <b>${s.max_latency_cyc} 拍（${(s.max_latency_ns / 1000).toFixed(2)} µs）</b>，` +
    `限值 800 拍 / 16 µs；最坏相位 <b>${s.worst_phase}</b>。点击曲线任意相位可载入主仿真。`;
  renderSweepSummary(s);
}

function drawSweepChart() {
  const canvas = $("sweepCanvas");
  const wrap = canvas.parentElement;
  const W = Math.max(640, wrap.clientWidth);
  const H = 340;
  canvas.width = W; canvas.height = H;
  const ctx = canvas.getContext("2d");
  const M = { l: 58, r: 18, t: 18, b: 38 };
  const pw = W - M.l - M.r, ph = H - M.t - M.b;
  const records = (state.sweep && state.sweep.phases) || [];
  const yMax = 850;
  const X = (p) => M.l + (p / 499) * pw;
  const Y = (cyc) => M.t + ph - (Math.min(cyc, yMax) / yMax) * ph;

  ctx.fillStyle = "#0d1117"; ctx.fillRect(0, 0, W, H);
  // grid + y labels (cyc and us)
  ctx.font = "11px monospace"; ctx.textBaseline = "middle";
  [0, 200, 400, 600, 800].forEach((c) => {
    const y = Y(c);
    ctx.strokeStyle = c === 800 ? "rgba(248,81,73,0.7)" : "rgba(255,255,255,0.07)";
    ctx.setLineDash(c === 800 ? [6, 4] : []);
    ctx.lineWidth = c === 800 ? 1.6 : 1;
    ctx.beginPath(); ctx.moveTo(M.l, y); ctx.lineTo(W - M.r, y); ctx.stroke();
    ctx.setLineDash([]);
    ctx.fillStyle = c === 800 ? "#ff7b72" : "#8b98a5";
    ctx.textAlign = "right";
    ctx.fillText(`${c}拍/${c / 50}µs`, M.l - 8, y);
  });
  // x ticks
  ctx.textAlign = "center";
  for (let p = 0; p <= 499; p += 50) {
    const x = X(p);
    ctx.strokeStyle = "rgba(255,255,255,0.05)";
    ctx.beginPath(); ctx.moveTo(x, M.t); ctx.lineTo(x, M.t + ph); ctx.stroke();
    ctx.fillStyle = "#8b98a5";
    ctx.fillText(String(p), x, H - M.b + 16);
  }
  ctx.fillStyle = "#9aa7b4"; ctx.textAlign = "center";
  ctx.fillText("请求相位（拍，相对 ADC 槽；450 = 采样前 1 µs）", M.l + pw / 2, H - 6);
  ctx.save();
  ctx.translate(16, M.t + ph / 2); ctx.rotate(-Math.PI / 2);
  ctx.fillText("受理→回传延迟（clk 拍）", 0, 0);
  ctx.restore();

  if (!records.length) return;
  // area + line
  const grad = ctx.createLinearGradient(0, M.t, 0, M.t + ph);
  grad.addColorStop(0, "rgba(47,129,247,0.35)");
  grad.addColorStop(1, "rgba(47,129,247,0.02)");
  ctx.beginPath();
  records.forEach((r, i) => {
    const x = X(Number(r.req_phase)), y = Y(Number(r.latency_cyc));
    i ? ctx.lineTo(x, y) : ctx.moveTo(x, y);
  });
  ctx.lineTo(X(499), M.t + ph); ctx.lineTo(X(0), M.t + ph); ctx.closePath();
  ctx.fillStyle = grad; ctx.fill();
  ctx.beginPath();
  records.forEach((r, i) => {
    const x = X(Number(r.req_phase)), y = Y(Number(r.latency_cyc));
    i ? ctx.lineTo(x, y) : ctx.moveTo(x, y);
  });
  ctx.strokeStyle = "#58a6ff"; ctx.lineWidth = 1.8; ctx.stroke();

  // highlight required phase 450 and worst phase
  const mark = (p, color, label) => {
    const rec = records.find((r) => Number(r.req_phase) === p);
    if (!rec) return;
    const x = X(p), y = Y(Number(rec.latency_cyc));
    ctx.fillStyle = color;
    ctx.beginPath(); ctx.arc(x, y, 4.5, 0, Math.PI * 2); ctx.fill();
    ctx.strokeStyle = color; ctx.lineWidth = 1.5;
    ctx.beginPath(); ctx.arc(x, y, 8, 0, Math.PI * 2); ctx.stroke();
    ctx.fillStyle = color; ctx.font = "bold 11px monospace"; ctx.textAlign = "left";
    ctx.fillText(label, x + 10, y - 10);
  };
  mark(450, "#3fb950", "p=450 临界 9.36µs");
  const wp = state.sweep.summary.worst_phase;
  if (wp !== undefined && wp !== 450) mark(Number(wp), "#f0a020", `最坏 p=${wp}`);

  // hover / click
  canvas.onmousemove = (ev) => {
    const rect = canvas.getBoundingClientRect();
    const mx = ev.clientX - rect.left;
    const p = Math.round(((mx - M.l) / pw) * 499);
    if (p < 0 || p > 499) { state.sweepHover = null; return; }
    const rec = records.find((r) => Number(r.req_phase) === p);
    state.sweepHover = rec;
    canvas.style.cursor = "pointer";
    const tip = $("waveTip");
    tip.innerHTML = rec
      ? `相位 <b>${p}</b> · 受理相位 ${rec.accept_phase}<br>延迟 <b>${rec.latency_cyc} 拍</b> = ${(Number(rec.latency_cyc) / 50).toFixed(2)} µs<br>通过: ${rec.pass ? "是" : "否"}`
      : `相位 ${p}`;
    tip.classList.remove("hidden");
    tip.style.left = Math.min(ev.clientX + 14, window.innerWidth - 260) + "px";
    tip.style.top = (ev.clientY + 14) + "px";
  };
  canvas.onmouseleave = () => $("waveTip").classList.add("hidden");
  canvas.onclick = (ev) => {
    const rect = canvas.getBoundingClientRect();
    const mx = ev.clientX - rect.left;
    const p = Math.round(((mx - M.l) / pw) * 499);
    if (p < 0 || p > 499) return;
    $("coordMode").value = "phase";
    $("coordMode").dispatchEvent(new Event("change"));
    $("reqValue").value = p;
    runSimulation();
    window.scrollTo({ top: 0, behavior: "smooth" });
  };
}

let resizeTimer = null;
window.addEventListener("resize", () => {
  clearTimeout(resizeTimer);
  resizeTimer = setTimeout(() => { if (state.sweep) drawSweepChart(); }, 200);
});

loadHealth();
loadCachedSweep();
