#!/usr/bin/env python3
"""Run the full 500-phase request-phase sweep with Icarus and write
sim/build/sweep_results.json.  Then cross-check against tools/timing_model.py.

Usage: python3 tools/sweep.py [addr_hex] [workers]
"""
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "web"))
import runner  # noqa: E402


def main() -> int:
    addr = int(sys.argv[1], 0) if len(sys.argv) > 1 else 0x5A
    workers = int(sys.argv[2]) if len(sys.argv) > 2 else None

    print(f"Compiling testbench with {runner._tool('iverilog')} ...")
    runner.compile_sim(force="--force" in sys.argv)
    print(f"Running 500 phase sweeps (addr=0x{addr:02X}, workers={workers or 'auto'}) ...")
    payload = runner.run_sweep(addr=addr, workers=workers, use_cache=False)
    s = payload["summary"]
    print(json.dumps(s, indent=2))

    # Persist a human-readable latency table as CSV too.
    csv_path = runner.BUILD_DIR / "sweep_latency.csv"
    with csv_path.open("w") as f:
        f.write("req_phase,accept_phase,latency_cyc,latency_us,pass,fail\n")
        for r in payload["phases"]:
            lat = int(r.get("latency_cyc", -1))
            f.write(f"{r.get('req_phase')},{r.get('accept_phase')},"
                    f"{lat},{lat/50:.3f},{r.get('pass')},{r.get('fail')}\n")
    print(f"Wrote {runner.SWEEP_JSON} and {csv_path}")

    import subprocess
    rc = subprocess.run([sys.executable,
                         str(Path(__file__).resolve().parent / "timing_model.py")],
                        check=False).returncode
    return rc


if __name__ == "__main__":
    sys.exit(main())
