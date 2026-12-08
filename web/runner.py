#!/usr/bin/env python3
"""
runner.py - Icarus Verilog execution / result parsing for the calibration
SPI controller project.

Used both by the stdlib-only Python web app (web/app.py) and by the command
line sweep tools (tools/sweep.py).  No third-party Python packages required.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import threading
import uuid
from concurrent.futures import ThreadPoolExecutor, as_completed
from pathlib import Path
from typing import Any, Dict, List, Optional

ROOT = Path(__file__).resolve().parent.parent
RTL_DIR = ROOT / "rtl"
TB_DIR = ROOT / "tb"
BUILD_DIR = ROOT / "sim" / "build"
RUNS_DIR = ROOT / "runs"
VVP_PATH = BUILD_DIR / "tb_calib_spi.vvp"
SWEEP_JSON = BUILD_DIR / "sweep_results.json"

RTL_SOURCES = [
    RTL_DIR / "spi_engine.v",
    RTL_DIR / "calib_spi_ctrl.v",
]
TB_SOURCES = [
    TB_DIR / "spi_slave_fixture.v",
    TB_DIR / "tb_calib_spi.v",
]
ALL_SOURCES = RTL_SOURCES + TB_SOURCES

# Conda environments created for local self-test (no root / no apt in the
# sandbox).  In the Docker image iverilog/yosys live on PATH normally.
_EXTRA_PATH = Path.home() / "miniforge3" / "envs" / "eda" / "bin"


def _tool(name: str) -> str:
    found = shutil.which(name)
    if found:
        return found
    candidate = _EXTRA_PATH / name
    if candidate.exists():
        return str(candidate)
    return name  # let subprocess raise a clear error


def tool_versions() -> Dict[str, str]:
    versions: Dict[str, str] = {}
    for tool, args in (("iverilog", ["-V"]), ("yosys", ["--version"]), ("vvp", ["-V"])):
        try:
            p = subprocess.run([_tool(tool), *args], capture_output=True,
                               text=True, timeout=20)
            out = (p.stdout or p.stderr).strip().splitlines()
            versions[tool] = out[0] if out else "unknown"
        except Exception as exc:  # pragma: no cover - environment dependent
            versions[tool] = f"unavailable ({exc.__class__.__name__})"
    return versions


def compile_sim(force: bool = False) -> Path:
    """Compile the testbench with Icarus if needed; return the vvp path."""
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    newest_src = max(p.stat().st_mtime for p in ALL_SOURCES)
    if (not force and VVP_PATH.exists()
            and VVP_PATH.stat().st_mtime >= newest_src):
        return VVP_PATH

    cmd = [_tool("iverilog"), "-g2012", "-Wall", "-o", str(VVP_PATH),
           *[str(p) for p in ALL_SOURCES]]
    proc = subprocess.run(cmd, capture_output=True, text=True, timeout=180)
    if proc.returncode != 0:
        raise RuntimeError(
            f"iverilog compile failed (rc={proc.returncode})\n"
            f"STDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}")
    return VVP_PATH


# ---------------------------------------------------------------------------
# Parsing of the TB text protocol
# ---------------------------------------------------------------------------
def _kv_tokens(text: str) -> Dict[str, str]:
    out: Dict[str, str] = {}
    for m in re.finditer(r"([A-Za-z_][A-Za-z0-9_]*)=([^\s]+)", text):
        out[m.group(1)] = m.group(2)
    return out


def parse_results_text(text: str) -> Dict[str, Any]:
    params: Dict[str, Any] = {}
    events: List[Dict[str, Any]] = []
    checks: List[Dict[str, Any]] = []
    summary: Dict[str, Any] = {}
    sweep: Optional[Dict[str, Any]] = None
    log_lines: List[str] = []

    for raw in text.splitlines():
        line = raw.rstrip()
        if not line.strip():
            continue
        log_lines.append(line)
        if line.startswith("PARAM "):
            params = _kv_tokens(line)
        elif line.startswith("EVENT "):
            tokens = _kv_tokens(line)
            kind = tokens.pop("kind", "?")
            ev: Dict[str, Any] = {"kind": kind, "raw": line}
            for k, v in tokens.items():
                ev[k] = _coerce(v)
            events.append(ev)
        elif line.startswith("CHECK "):
            tokens = _kv_tokens(line)
            checks.append({
                "name": tokens.get("name", "?"),
                "result": tokens.get("result", "?"),
                "detail": line.split("detail=", 1)[1] if "detail=" in line else "",
                "raw": line,
            })
        elif line.startswith("SUMMARY "):
            summary = _kv_tokens(line)
            for k in list(summary):
                summary[k] = _coerce(summary[k])
        elif line.startswith("SWEEP_RESULT "):
            sweep = _kv_tokens(line)
            for k in list(sweep):
                sweep[k] = _coerce(sweep[k])

    failed = [c for c in checks if c["result"] != "PASS"]
    ok = (not failed) and (int(summary.get("fail", 0) or 0) == 0)
    return {
        "params": params,
        "events": events,
        "checks": checks,
        "summary": summary,
        "sweep": sweep,
        "ok": ok,
        "failed_checks": [c["name"] for c in failed],
        "log": "\n".join(log_lines),
    }


def _coerce(v: str) -> Any:
    if v is None:
        return None
    if re.fullmatch(r"-?\d+", v):
        try:
            return int(v)
        except ValueError:
            pass
    if re.fullmatch(r"-?\d+\.\d+", v):
        try:
            return float(v)
        except ValueError:
            pass
    return v


def parse_trace_csv(path: Path) -> Dict[str, Any]:
    """Parse trace.csv into compact columnar JSON-friendly rows."""
    import csv
    if not path.exists():
        return {"columns": [], "rows": []}
    with path.open(newline="") as f:
        reader = csv.reader(f)
        try:
            columns = next(reader)
        except StopIteration:
            return {"columns": [], "rows": []}
        rows: List[List[Any]] = []
        for row in reader:
            out: List[Any] = []
            for cell in row:
                if cell in ("z", "x", "Z", "X"):
                    out.append(cell.lower())
                elif re.fullmatch(r"-?\d+", cell):
                    out.append(int(cell))
                else:
                    out.append(cell)
            rows.append(out)
    return {"columns": columns, "rows": rows}


# ---------------------------------------------------------------------------
# Single run
# ---------------------------------------------------------------------------
def run_once(req_phase: Optional[int] = 450,
             req_addr: int = 0x5A,
             rst_cycle: Optional[int] = None,
             req_cycle: Optional[int] = None,
             run_id: Optional[str] = None,
             extra_args: Optional[List[str]] = None,
             keep_artifacts: bool = True) -> Dict[str, Any]:
    vvp = compile_sim()
    run_id = run_id or uuid.uuid4().hex[:10]
    run_dir = RUNS_DIR / run_id
    run_dir.mkdir(parents=True, exist_ok=True)

    args: List[str] = [str(vvp)]
    if req_phase is not None and req_phase >= 0:
        args.append(f"+REQ_PHASE={int(req_phase)}")
    if req_cycle is not None and req_cycle >= 0:
        args.append(f"+REQ_CYCLE={int(req_cycle)}")
    args.append(f"+REQ_ADDR={int(req_addr) & 0xFF}")
    if rst_cycle is not None and rst_cycle >= 0:
        args.append(f"+RST_CYCLE={int(rst_cycle)}")
    if extra_args:
        args.extend(extra_args)

    proc = subprocess.run(args, cwd=run_dir, capture_output=True,
                          text=True, timeout=180)
    (run_dir / "stdout.log").write_text(
        f"$ {' '.join(args)}\n\n--- stdout ---\n{proc.stdout}\n--- stderr ---\n{proc.stderr}")

    results_path = run_dir / "results.txt"
    if results_path.exists():
        parsed = parse_results_text(results_path.read_text(errors="replace"))
    else:
        parsed = parse_results_text(proc.stdout + proc.stderr)

    trace = parse_trace_csv(run_dir / "trace.csv")
    vcd_path = run_dir / "wave.vcd"

    samples = [e for e in parsed["events"] if e.get("kind") == "adc_sample"]
    receipts = [e for e in parsed["events"] if e.get("kind") == "rsp"]
    accepts = [e for e in parsed["events"] if e.get("kind") == "accept"]
    cs_falls = [e for e in parsed["events"] if e.get("kind") == "adc_cs_fall"]

    return {
        "run_id": run_id,
        "run_dir": str(run_dir),
        "returncode": proc.returncode,
        "args": args[1:],
        "ok": parsed["ok"] and proc.returncode == 0,
        "results": parsed,
        "trace": trace,
        "samples": samples,
        "receipts": receipts,
        "accepts": accepts,
        "adc_cs_falls": cs_falls,
        "has_vcd": vcd_path.exists(),
        "vcd_size": vcd_path.stat().st_size if vcd_path.exists() else 0,
        "stdout_tail": "\n".join((proc.stdout + proc.stderr).splitlines()[-40:]),
    }


# ---------------------------------------------------------------------------
# Full phase sweep (500 independent short vvp runs, parallel)
# ---------------------------------------------------------------------------
_SWEEP_LOCK = threading.Lock()
_SWEEP_CACHE: Dict[str, Any] = {}


def run_sweep(addr: int = 0x5A, workers: Optional[int] = None,
              phases: Optional[List[int]] = None,
              use_cache: bool = True) -> Dict[str, Any]:
    cache_key = f"addr={addr}&phases={phases is not None}"
    if use_cache and cache_key in _SWEEP_CACHE:
        return _SWEEP_CACHE[cache_key]

    vvp = compile_sim()
    phase_list = phases if phases is not None else list(range(500))
    workers = workers or min(8, (os.cpu_count() or 4))

    def one_phase(p: int) -> Dict[str, Any]:
        with tempfile.TemporaryDirectory(prefix="sweep_", dir=str(RUNS_DIR)) as d:
            args = [str(vvp), "+QUIET", "+NO_VCD", "+NO_TRACE",
                    f"+REQ_PHASE={p}", f"+REQ_ADDR={int(addr) & 0xFF}"]
            try:
                proc = subprocess.run(args, cwd=d, capture_output=True,
                                      text=True, timeout=60)
            except subprocess.TimeoutExpired:
                return {"req_phase": p, "error": "timeout", "pass": False}
            m = re.search(r"SWEEP_RESULT\s+(.*)", proc.stdout)
            if not m:
                return {"req_phase": p, "error":
                        (proc.stderr or proc.stdout)[-500:], "pass": False}
            tok = _kv_tokens(m.group(1))
            rec = {k: _coerce(v) for k, v in tok.items()}
            rec["req_phase"] = p
            rec["pass"] = (
                int(rec.get("fail", 1)) == 0
                and int(rec.get("adc_intervals_ok", 0)) == 1
                and int(rec.get("cs_excl_ok", 0)) == 1
                and int(rec.get("sck_ok", 0)) == 1
                and int(rec.get("data_ok", 0)) == 1
            )
            return rec

    records: List[Dict[str, Any]] = []
    with ThreadPoolExecutor(max_workers=workers) as pool:
        futs = {pool.submit(one_phase, p): p for p in phase_list}
        for fut in as_completed(futs):
            records.append(fut.result())

    records.sort(key=lambda r: r.get("req_phase", -1))
    lat = [int(r.get("latency_cyc", -1)) for r in records if "latency_cyc" in r]
    passed = sum(1 for r in records if r.get("pass"))
    worst = max(records, key=lambda r: int(r.get("latency_cyc", -1))) if records else {}
    summary = {
        "addr": int(addr) & 0xFF,
        "total": len(records),
        "passed": passed,
        "failed": len(records) - passed,
        "max_latency_cyc": max(lat) if lat else None,
        "max_latency_ns": (max(lat) * 20) if lat else None,
        "limit_cyc": 800,
        "limit_ns": 16000,
        "worst_phase": worst.get("req_phase"),
        "worst_latency_cyc": worst.get("latency_cyc"),
        "workers": workers,
    }
    payload = {"summary": summary, "phases": records}
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    SWEEP_JSON.write_text(json.dumps(payload, indent=2))
    with _SWEEP_LOCK:
        _SWEEP_CACHE[cache_key] = payload
    return payload


if __name__ == "__main__":
    # Minimal CLI: python3 web/runner.py once [phase] [addr] [rst_cycle]
    import sys
    phase = int(sys.argv[1]) if len(sys.argv) > 1 else 450
    addr = int(sys.argv[2], 0) if len(sys.argv) > 2 else 0x5A
    rst = int(sys.argv[3]) if len(sys.argv) > 3 else None
    res = run_once(req_phase=phase, req_addr=addr, rst_cycle=rst)
    print(json.dumps({k: v for k, v in res.items() if k != "trace"},
                     indent=2, ensure_ascii=False))
