# Makefile for the calibration-SPI shared-bus controller project.
# All simulation is done with Icarus Verilog; synthesis checks with Yosys.

SHELL := /bin/bash
PYTHON ?= python3

# Locate the EDA tools: prefer PATH, fall back to a conda env installed
# into the home directory for the rootless sandbox.
CONDA_EDA_BIN := $(HOME)/miniforge3/envs/eda/bin
IVERILOG_BIN  := $(or $(shell command -v iverilog 2>/dev/null),$(wildcard $(CONDA_EDA_BIN)/iverilog))
VVP_BIN       := $(or $(shell command -v vvp 2>/dev/null),$(wildcard $(CONDA_EDA_BIN)/vvp))
YOSYS_BIN     := $(or $(shell command -v yosys 2>/dev/null),$(wildcard $(CONDA_EDA_BIN)/yosys))

RTL := rtl/spi_engine.v rtl/calib_spi_ctrl.v
TB  := tb/spi_slave_fixture.v tb/tb_calib_spi.v
VVP_OUT := sim/build/tb_calib_spi.vvp

.PHONY: all build run-critical run-reset sweep yosys selftest web clean help

all: build

help:
	@echo "EDA tools:"
	@echo "  iverilog : $(IVERILOG_BIN)"
	@echo "  vvp      : $(VVP_BIN)"
	@echo "  yosys    : $(YOSYS_BIN)"
	@echo ""
	@echo "Targets:"
	@echo "  make build        compile RTL+TB with Icarus into $(VVP_OUT)"
	@echo "  make run-critical run phase=450 (request 1 us before ADC) -> runs/critical"
	@echo "  make run-reset    run the reset-abort scenario (RST_CYCLE=790) -> runs/reset_demo"
	@echo "  make sweep        run all 500 request phases + timing-model check"
	@echo "  make yosys        Yosys synthesis + latch check"
	@echo "  make selftest     build + critical + reset + sweep + yosys"
	@echo "  make web          start the Python web UI on http://0.0.0.0:8000"
	@echo "  make clean        remove generated sim/build artifacts and runs"

build: $(VVP_OUT)

$(VVP_OUT): $(RTL) $(TB)
	@mkdir -p sim/build
	"$(IVERILOG_BIN)" -g2012 -Wall -o $@ $(RTL) $(TB)
	@echo "Built $@"

runs/critical: $(VVP_OUT)
	@mkdir -p runs/critical
	cd runs/critical && "$(VVP_BIN)" "$(CURDIR)/$(VVP_OUT)" +REQ_PHASE=450 +REQ_ADDR=90

run-critical: runs/critical
	@grep -E 'SUMMARY|CHECK name=(latency_le_16us|table_data_match|adc_period_final|cs_mutex_final)' runs/critical/results.txt

runs/reset_demo: $(VVP_OUT)
	@mkdir -p runs/reset_demo
	cd runs/reset_demo && "$(VVP_BIN)" "$(CURDIR)/$(VVP_OUT)" \
	  +REQ_PHASE=450 +REQ_ADDR=90 +RST_CYCLE=790 +RST_PULSE=12

run-reset: runs/reset_demo
	@grep -E 'SUMMARY|reset_release|post_reset_new_result|no_stale_primary' runs/reset_demo/results.txt

sweep: build
	$(PYTHON) -I tools/sweep.py 0x5A 8

yosys:
	bash tools/yosys_check.sh

selftest: build run-critical run-reset sweep yosys
	@echo "=================================================="
	@echo "SELFTEST COMPLETE - sim/build/sweep_results.json"
	@echo "=================================================="

web:
	$(PYTHON) web/app.py --host 0.0.0.0 --port 8000

clean:
	rm -rf sim/build runs
	@mkdir -p sim/build runs
