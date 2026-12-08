#!/usr/bin/env python3
"""
app.py - Python web UI for the calibration-SPI shared-bus Verilog controller.

Stdlib-only HTTP server (no pip dependencies).  It drives Icarus Verilog via
web/runner.py and serves:
  GET  /                     single-page UI (web/static/index.html)
  GET  /static/<asset>       JS/CSS
  GET  /api/health           tool versions + last sweep summary
  POST /api/run              run one parameterised simulation
  POST /api/sweep            run the 500-phase sweep (parallel)
  GET  /api/sweep            read the last sweep_results.json
  GET  /api/vcd/<run_id>     download the real wave.vcd of a run

Run locally:   python3 web/app.py --host 127.0.0.1 --port 8000
In Docker:     docker compose up --build
"""

from __future__ import annotations

import argparse
import json
import mimetypes
import re
import sys
import traceback
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlparse

sys.path.insert(0, str(Path(__file__).resolve().parent))
import runner  # noqa: E402

STATIC_DIR = Path(__file__).resolve().parent / "static"
RUN_ID_RE = re.compile(r"^[A-Za-z0-9_-]{6,40}$")


class Handler(BaseHTTPRequestHandler):
    server_version = "CalibSPI/1.0"

    # ---- helpers ---------------------------------------------------------
    def _send_json(self, obj, status: int = 200):
        body = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def _send_file(self, path: Path, content_type: str | None = None,
                   download_name: str | None = None):
        if not path.exists() or not path.is_file():
            self._send_json({"error": f"not found: {path.name}"}, 404)
            return
        ctype = content_type or mimetypes.guess_type(str(path)) or \
            "application/octet-stream"
        data = path.read_bytes()
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        if download_name:
            self.send_header("Content-Disposition",
                             f'attachment; filename="{download_name}"')
        self.end_headers()
        self.wfile.write(data)

    def _read_json_body(self) -> dict:
        length = int(self.headers.get("Content-Length", 0) or 0)
        if length <= 0:
            return {}
        if length > 4 * 1024 * 1024:
            raise ValueError("request body too large")
        raw = self.rfile.read(length)
        data = json.loads(raw.decode("utf-8"))
        if not isinstance(data, dict):
            raise ValueError("JSON object required")
        return data

    def log_message(self, fmt, *args):  # quieter, single-line logs
        sys.stderr.write("[web] %s - %s\n" % (self.address_string(), fmt % args))

    # ---- routing ---------------------------------------------------------
    def do_GET(self):
        parsed = urlparse(self.path)
        path = parsed.path
        try:
            if path in ("/", "/index.html"):
                self._send_file(STATIC_DIR / "index.html", "text/html; charset=utf-8")
            elif path.startswith("/static/"):
                name = Path(path[len("/static/"):]).name  # no traversal
                self._send_file(STATIC_DIR / name)
            elif path == "/api/health":
                self._send_json({
                    "tools": runner.tool_versions(),
                    "sweep": _load_sweep_summary(),
                })
            elif path == "/api/sweep":
                payload = _load_sweep_json()
                if payload is None:
                    self._send_json({"available": False})
                else:
                    self._send_json({"available": True, **payload})
            elif path.startswith("/api/vcd/"):
                run_id = path.rsplit("/", 1)[-1]
                if not RUN_ID_RE.match(run_id):
                    self._send_json({"error": "bad run id"}, 400)
                    return
                self._send_file(runner.RUNS_DIR / run_id / "wave.vcd",
                                "text/vcd", f"calib_spi_{run_id}.vcd")
            elif path.startswith("/api/results/"):
                run_id = path.rsplit("/", 1)[-1]
                if not RUN_ID_RE.match(run_id):
                    self._send_json({"error": "bad run id"}, 400)
                    return
                self._send_file(runner.RUNS_DIR / run_id / "results.txt",
                                "text/plain; charset=utf-8",
                                f"results_{run_id}.txt")
            else:
                self._send_json({"error": "unknown route", "path": path}, 404)
        except Exception as exc:  # noqa: BLE001
            traceback.print_exc()
            self._send_json({"error": str(exc)}, 500)

    def do_POST(self):
        parsed = urlparse(self.path)
        path = parsed.path
        try:
            body = self._read_json_body()
            if path == "/api/run":
                self._handle_run(body)
            elif path == "/api/sweep":
                self._handle_sweep(body)
            else:
                self._send_json({"error": "unknown route", "path": path}, 404)
        except Exception as exc:  # noqa: BLE001
            traceback.print_exc()
            self._send_json({"error": f"{exc.__class__.__name__}: {exc}"}, 400)

    # ---- API handlers ----------------------------------------------------
    def _handle_run(self, body: dict):
        mode = str(body.get("mode", "phase")).lower()
        addr = _clamp_int(body.get("addr", 0x5A), 0, 255, 0x5A)
        rst_raw = body.get("rst_cycle", None)
        rst_cycle = None if rst_raw in (None, "", -1, "-1") else \
            _clamp_int(rst_raw, 0, 1000000, 790)

        kwargs: dict = {"req_addr": addr, "rst_cycle": rst_cycle}
        if mode == "cycle":
            cycle = _clamp_int(body.get("req_cycle", 462), 0, 1000000, 462)
            kwargs["req_phase"] = None
            kwargs["req_cycle"] = cycle
        else:
            phase = _clamp_int(body.get("req_phase", 450), 0, 499, 450)
            kwargs["req_phase"] = phase
            kwargs["req_cycle"] = None

        result = runner.run_once(**kwargs)
        # Trace is already JSON-serialisable plain data.
        self._send_json(result)

    def _handle_sweep(self, body: dict):
        addr = _clamp_int(body.get("addr", 0x5A), 0, 255, 0x5A)
        workers = body.get("workers")
        workers = int(workers) if workers else None
        payload = runner.run_sweep(addr=addr, workers=workers, use_cache=False)
        self._send_json(payload)


def _clamp_int(value, lo: int, hi: int, default: int) -> int:
    try:
        iv = int(value)
    except (TypeError, ValueError):
        return default
    return max(lo, min(hi, iv))


def _load_sweep_json():
    if runner.SWEEP_JSON.exists():
        try:
            return json.loads(runner.SWEEP_JSON.read_text())
        except Exception:  # noqa: BLE001
            return None
    return None


def _load_sweep_summary():
    payload = _load_sweep_json()
    return payload.get("summary") if payload else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=8000)
    args = ap.parse_args()

    runner.compile_sim()  # fail fast with a clear message if iverilog is absent
    httpd = ThreadingHTTPServer((args.host, args.port), Handler)
    print(f"Calib SPI web UI: http://{args.host}:{args.port}")
    print(f"Tools: {json.dumps(runner.tool_versions(), ensure_ascii=False)}")
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        print("\nshutting down")


if __name__ == "__main__":
    main()
