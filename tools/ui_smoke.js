/* UI smoke test: load index.html + app.js in jsdom with a stubbed 2D canvas
 * context and mocked fetch backed by REAL responses captured from the running
 * Icarus-backed web API (/tmp/api_run.json, /tmp/api_sweep.json).
 *
 * Run: NODE_PATH=/tmp/uismoke/node_modules node tools/ui_smoke.js
 */
"use strict";
const fs = require("fs");
const { JSDOM } = require("jsdom");

const ROOT = "/workspace";
const html = fs.readFileSync(`${ROOT}/web/static/index.html`, "utf8");
const runJson = JSON.parse(fs.readFileSync("/tmp/api_run.json", "utf8"));
const sweepJson = JSON.parse(fs.readFileSync("/tmp/api_sweep.json", "utf8"));

const dom = new JSDOM(html, {
  url: "http://localhost:8000/",
  runScripts: "outside-only",
  pretendToBeVisual: true,
});
const { window } = dom;

// Stub the 2D context: every method is a no-op, every property settable.
function makeCtx() {
  const store = {};
  const grad = { addColorStop() {} };
  return new Proxy(store, {
    get(t, prop) {
      if (prop in t) return t[prop];
      if (prop === "canvas") return {};
      if (typeof prop === "string" && prop.startsWith("create") && prop.endsWith("Gradient")) {
        return () => grad;
      }
      return () => {};
    },
    set(t, prop, value) { t[prop] = value; return true; },
  });
}
window.HTMLCanvasElement.prototype.getContext = function () { return makeCtx(); };

window.fetch = async (url, opts) => {
  const u = String(url);
  if (u === "/api/health") {
    return { ok: true, json: async () => ({ tools: { iverilog: "iv12", yosys: "y071" }, sweep: sweepJson.summary }) };
  }
  if (u === "/api/sweep" && opts && opts.method === "POST") {
    return { ok: true, json: async () => sweepJson };
  }
  if (u === "/api/sweep") {
    return { ok: true, json: async () => ({ available: true, ...sweepJson }) };
  }
  if (u === "/api/run") {
    return { ok: true, json: async () => runJson };
  }
  return { ok: false, json: async () => ({ error: "unhandled " + u }) };
};

(async () => {
  window.eval(fs.readFileSync(`${ROOT}/web/static/app.js`, "utf8"));
  await new Promise((r) => setTimeout(r, 300));

  // Initial cached sweep chart should have drawn.
  const sweepCanvas = window.document.getElementById("sweepCanvas");
  console.log("after load: sweep canvas width =", sweepCanvas.width,
    "| meta:", window.document.getElementById("sweepMeta").textContent.slice(0, 70));

  // Click the main run button (defaults: phase 450, addr 5A, no reset).
  window.document.getElementById("runBtn").click();
  await new Promise((r) => setTimeout(r, 400));

  const doc = window.document;
  const out = {
    verdict: doc.getElementById("verdictBadge").textContent,
    verdictClassFail: doc.getElementById("verdictBadge").classList.contains("fail"),
    checkItems: doc.querySelectorAll("#checkList .check-item").length,
    failedItems: doc.querySelectorAll("#checkList .check-item.fail").length,
    cardLatency: doc.getElementById("cardLatency").textContent,
    cardAdc: doc.getElementById("cardAdc").textContent,
    cardRsp: doc.getElementById("cardRsp").textContent,
    cardPeriod: doc.getElementById("cardPeriod").textContent,
    cardMutex: doc.getElementById("cardMutex").textContent,
    sampleRows: doc.querySelectorAll("#sampleTable tbody tr").length,
    receiptRows: doc.querySelectorAll("#receiptTable tbody tr").length,
    waveCanvasW: doc.getElementById("waveCanvas").width,
    vcdHref: doc.getElementById("vcdLink").getAttribute("href"),
    resultsHref: doc.getElementById("resultsLink").getAttribute("href"),
    runState: doc.getElementById("runState").textContent,
    logLen: doc.getElementById("logPre").textContent.length,
  };
  console.log(JSON.stringify(out, null, 2));

  // Also exercise the reset preset path's parameter validation + click flow
  // with the reset response fixture.
  const resetJson = JSON.parse(fs.readFileSync("/tmp/api_reset.json", "utf8"));
  window.fetch = async (url) => {
    if (String(url) === "/api/run") return { ok: true, json: async () => resetJson };
    if (String(url) === "/api/health") return { ok: true, json: async () => ({ tools: {} }) };
    if (String(url) === "/api/sweep") return { ok: true, json: async () => ({ available: false }) };
    return { ok: false, json: async () => ({}) };
  };
  doc.getElementById("presetReset").click();
  await new Promise((r) => setTimeout(r, 400));
  const resetOut = {
    verdict: doc.getElementById("verdictBadge").textContent,
    receiptRows: doc.querySelectorAll("#receiptTable tbody tr").length,
    cardRsp: doc.getElementById("cardRsp").textContent,
    checkItems: doc.querySelectorAll("#checkList .check-item").length,
    failedItems: doc.querySelectorAll("#checkList .check-item.fail").length,
  };
  console.log("reset preset:", JSON.stringify(resetOut));

  const ok = out.verdict === "PASS" && !out.verdictClassFail &&
    out.failedItems === 0 && out.checkItems >= 10 &&
    out.sampleRows === 3 && out.receiptRows === 1 && out.waveCanvasW > 1000 &&
    /\/api\/vcd\//.test(out.vcdHref) &&
    resetOut.verdict === "PASS" && resetOut.failedItems === 0;
  console.log(ok ? "UI_SMOKE PASS" : "UI_SMOKE FAIL");
  process.exit(ok ? 0 : 1);
})().catch((e) => { console.error("UI_SMOKE ERROR", e); process.exit(2); });
