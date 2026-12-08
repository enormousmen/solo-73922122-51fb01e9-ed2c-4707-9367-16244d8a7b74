#!/usr/bin/env bash
# One-shot self-test: build, critical phase, reset abort, full phase sweep
# with model cross-check, and Yosys synthesis/latch check.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

# Use a rootless conda EDA env if the tools are not on PATH.
if ! command -v iverilog >/dev/null 2>&1 && [ -x "$HOME/miniforge3/envs/eda/bin/iverilog" ]; then
  export PATH="$HOME/miniforge3/envs/eda/bin:$PATH"
fi

echo "########## 1/5 Icarus compile (Wall) ##########"
mkdir -p sim/build
iverilog -g2012 -Wall -o sim/build/tb_calib_spi.vvp \
  rtl/spi_engine.v rtl/calib_spi_ctrl.v \
  tb/spi_slave_fixture.v tb/tb_calib_spi.v

echo "########## 2/5 Critical phase 450 (1 us before ADC) ##########"
mkdir -p runs/critical
( cd runs/critical && vvp "$ROOT/sim/build/tb_calib_spi.vvp" \
    +REQ_PHASE=450 +REQ_ADDR=90 > stdout.log 2>&1 )
grep -E 'SUMMARY|CHECK name=(latency_le_16us|table_data_match|table_wire_frame|adc_period_final|cs_mutex_final)' \
  runs/critical/results.txt

echo "########## 3/5 Reset-abort scenario (RST_CYCLE=790) ##########"
mkdir -p runs/reset_demo
( cd runs/reset_demo && vvp "$ROOT/sim/build/tb_calib_spi.vvp" \
    +REQ_PHASE=450 +REQ_ADDR=90 +RST_CYCLE=790 +RST_PULSE=12 > stdout.log 2>&1 )
grep -E 'SUMMARY|reset_release|post_reset_new_result|no_stale_primary_after_reset' \
  runs/reset_demo/results.txt

echo "########## 4/5 Full 500-phase sweep + timing model ##########"
python3 -I tools/sweep.py 0x5A 8

echo "########## 5/5 Yosys synthesis + latch check ##########"
bash tools/yosys_check.sh

echo "ALL SELFTEST STAGES PASSED"
