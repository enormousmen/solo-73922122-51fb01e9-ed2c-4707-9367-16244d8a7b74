#!/usr/bin/env bash
#==============================================================================
# yosys_check.sh - Synthesize the controller with Yosys and fail if:
#   * Yosys reports an error,
#   * the design contains inferred latches ($latch cells),
#   * the generic synth pass cannot complete / check reports problems.
#
# The testbench and slave fixture are simulation-only and are NOT synthesized.
#==============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
mkdir -p sim/build

# Allow a conda-installed Yosys in the sandbox without root; in the Docker
# image yosys is already on PATH.
if ! command -v yosys >/dev/null 2>&1 && [ -x "$HOME/miniforge3/envs/eda/bin/yosys" ]; then
  export PATH="$HOME/miniforge3/envs/eda/bin:$PATH"
fi

YOSYS_LOG="$ROOT/sim/build/yosys.log"
YOSYS_SCRIPT="$ROOT/sim/build/yosys_check.ys"
SYNTH_V="$ROOT/sim/build/calib_spi_synth.v"

cat > "$YOSYS_SCRIPT" <<'EOF'
# Read only the synthesizable RTL (not the simulation fixture/TB).
read_verilog -sv rtl/spi_engine.v rtl/calib_spi_ctrl.v

hierarchy -top calib_spi_ctrl

# Expand processes (infers FFs / muxes / latches from incomplete assigns).
proc
opt

# Report the pre-synth cell inventory (this is where $latch would show up).
stat
check

# Full generic synthesis flow for the top module.
synth -top calib_spi_ctrl

check
stat

# Emit the gate-level netlist as evidence the flow completed.
write_verilog -noexpr sim/build/calib_spi_synth.v
EOF

echo "== Running Yosys =="
yosys -s "$YOSYS_SCRIPT" > "$YOSYS_LOG" 2>&1
echo "Yosys finished; log: $YOSYS_LOG"

rc=0

# 1) Yosys errors / explicit latch warnings.
if grep -Eq '^ERROR|Error:|YOSYS ERROR' "$YOSYS_LOG"; then
  echo "FAIL: Yosys reported an error:"
  grep -E '^ERROR|Error:' "$YOSYS_LOG" | head -20
  rc=1
fi

# 2) Inferred latches.  Yosys stat lines look like:  "      3   $latch";
#    the standard "PROC_DLATCH pass" execution line is not a cell and is
#    excluded.  The written gate netlist is checked too ($_DLATCH_* cells).
if grep -E '\$latch([^A-Za-z0-9_]|$)' "$YOSYS_LOG" \
      | grep -v 'Executing PROC_DLATCH' \
      | grep -q .; then
  echo "FAIL: inferred \$latch cells found in Yosys log:"
  grep -E '\$latch([^A-Za-z0-9_]|$)' "$YOSYS_LOG" | grep -v 'Executing PROC_DLATCH' | head -20
  rc=1
else
  echo "PASS: no \$latch cells in Yosys statistics"
fi

if [ -f "$SYNTH_V" ] && grep -qE '\$_DLATCH|\$_LATCH' "$SYNTH_V"; then
  echo "FAIL: latch instance found in synthesized netlist $SYNTH_V"
  grep -iE 'latch' "$SYNTH_V" | head
  rc=1
else
  echo "PASS: no latch instances in $SYNTH_V"
fi

# 3) The synthesized netlist must contain the expected sequential cells
#    ($_SDFF_* / $_DFF_* flip-flops; our reset is synchronous -> SDFF).
if [ -f "$SYNTH_V" ] && grep -qE '\$_S?DFF' "$SYNTH_V"; then
  dff_count=$(grep -cE '\$_S?DFF' "$SYNTH_V" || true)
  echo "PASS: synthesized netlist contains $dff_count flip-flop cell lines"
else
  echo "FAIL: no flip-flop cells in synthesized netlist"
  rc=1
fi

echo
echo "== Yosys cell inventory (sequential / latch related) =="
grep -E '^\s+[0-9]+\s+\$(sdff|sdffe|dff|dffe|latch|dlatch)' "$YOSYS_LOG" \
  | sort | uniq -c | sed 's/^/  /' || true
echo "== Gate netlist cell totals =="
grep -oE '\$_[A-Z0-9_]+' "$SYNTH_V" 2>/dev/null | sort | uniq -c \
  | sort -rn | sed 's/^/  /' | head -25 || true

if [ "$rc" -eq 0 ]; then
  echo "YOSYS_CHECK: PASS (synthesizable, no unexpected latches)"
else
  echo "YOSYS_CHECK: FAIL"
fi
exit "$rc"
