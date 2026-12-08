#!/usr/bin/env python3
"""
timing_model.py - cycle-accurate model of calib_spi_ctrl arbitration.

It mirrors the RTL constants and edge accounting:
  clk 50 MHz (20 ns), SPI 5 MHz -> 10 clk/bit
  ADC period 500 cycles, ADC frame 16 bits, table frame 24 bits
  CS_SETUP=2, CS_HOLD=2, FIT_MARGIN=4
  TBL_OCC = CS_SETUP + CS_HOLD + 24*10 + 5 = 249
  TBL_FIT_PHASE = 500 - 249 - 4 = 247

Measurement convention used by the testbench (and reproduced here):
  * a phase-P request is sampled by the DUT at edge A = E0 + P, where E0 is
    the first ADC slot decision edge after reset release (slot_cnt == 0);
  * the pending flag is set after edge A, so the first arbitration that can
    start the table is edge A+1 with slot phase (P+1) mod 500;
  * an ADC slot started at edge E_k occupies the FSM until IDLE is sampled at
    E_k + 169;
  * a table decision at edge s presents tbl_rsp_valid at s+248 (NBA) and the
    TB monitor catches it at edge s+249, hence measured latency = s+249-P.

Run:  python3 tools/timing_model.py [sweep_results.json]
Without the JSON it only prints the predicted latency table / worst case.
With the sweep JSON it compares every measured phase against the model.
"""

import json
import sys
from pathlib import Path

ADC_PERIOD = 500
SCK_BIT = 10
CS_SETUP = 2
CS_HOLD = 2
FIT_MARGIN = 4
TBL_BITS = 24
TBL_OCC = CS_SETUP + CS_HOLD + TBL_BITS * SCK_BIT + 5
TBL_FIT_PHASE = ADC_PERIOD - TBL_OCC - FIT_MARGIN

ADC_READY_OFFSET = 169      # decision edge after an ADC slot start
TBL_RSP_MON_OFFSET = 249    # table decision edge -> TB response monitor edge
LIMIT_CYC = 800             # 16 us


def table_start_edge(p: int) -> int:
    """Return the absolute edge coordinate s (relative E0=0) where the table
    transaction for a request accepted at phase p is started."""
    e = p + 1  # first arbitration edge with pending visible
    q = e % ADC_PERIOD

    # If the first arbitration falls inside the first ADC transaction, the
    # FSM only becomes IDLE at edge ADC_READY_OFFSET (phase 169).
    if e <= ADC_READY_OFFSET - 1:  # e in [1,168] -> ADC still running
        return ADC_READY_OFFSET

    # At a slot-0 boundary the ADC has priority.
    if q == 0:
        return ADC_PERIOD + ADC_READY_OFFSET

    if q <= TBL_FIT_PHASE:
        return e

    # Does not fit before the next ADC slot: wait for the ADC at E=500 and
    # start the table in the following idle gap at phase 169.
    return ADC_PERIOD + ADC_READY_OFFSET


def predicted_latency_cycles(p: int) -> int:
    s = table_start_edge(p)
    return s + TBL_RSP_MON_OFFSET - p


def main() -> int:
    preds = {p: predicted_latency_cycles(p) for p in range(ADC_PERIOD)}
    worst_p = max(preds, key=preds.get)
    print(f"RTL constants: TBL_OCC={TBL_OCC} TBL_FIT_PHASE={TBL_FIT_PHASE} "
          f"limit={LIMIT_CYC} cyc (16 us)")
    print(f"Predicted worst latency: phase={worst_p} "
          f"latency={preds[worst_p]} cyc = {preds[worst_p]*20} ns "
          f"({preds[worst_p]*20/1000:.2f} us)")
    # Print the latency profile around the interesting boundaries.
    for p in [0, 1, 100, 168, 169, 170, 246, 247, 248, 449, 450, 499]:
        print(f"  phase {p:3d}: start_edge={table_start_edge(p):4d} "
              f"latency={preds[p]:3d} cyc ({preds[p]*20/1000:.2f} us)")

    json_path = Path(sys.argv[1]) if len(sys.argv) > 1 else \
        Path(__file__).resolve().parent.parent / "sim" / "build" / "sweep_results.json"
    if not json_path.exists():
        print(f"\nNo sweep JSON at {json_path}; model-only report.")
        return 0

    data = json.loads(json_path.read_text())
    records = {r["req_phase"]: r for r in data["phases"]}
    mismatches = []
    over_limit = []
    failed_runs = []
    for p, pred in preds.items():
        rec = records.get(p)
        if rec is None:
            mismatches.append((p, pred, None))
            continue
        meas = rec.get("latency_cyc")
        if meas != pred:
            mismatches.append((p, pred, meas))
        if int(meas) > LIMIT_CYC:
            over_limit.append((p, meas))
        if not rec.get("pass", False):
            failed_runs.append((p, rec.get("fail"), rec.get("error", "")))

    print(f"\nCompared {len(records)} measured phases against the model.")
    if mismatches:
        print(f"  MODEL MISMATCHES: {len(mismatches)} (first 10):")
        for m in mismatches[:10]:
            print("   ", m)
    else:
        print("  All 500 measured latencies match the cycle-accurate model exactly.")
    if over_limit:
        print(f"  OVER 16us LIMIT: {over_limit}")
    else:
        print("  All phases within 16 us limit.")
    if failed_runs:
        print(f"  FAILED SIM RUNS: {len(failed_runs)} (first 10):")
        for f in failed_runs[:10]:
            print("   ", f)
    ok = not mismatches and not over_limit and not failed_runs
    print("TIMING_MODEL_CHECK:", "PASS" if ok else "FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
