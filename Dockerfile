# Docker image for the Calibration-Table × ADC shared-SPI controller demo.
# Provides Icarus Verilog (simulation), Yosys (synthesis check) and Python 3
# (stdlib-only web UI).  No pip packages are needed.
FROM debian:bookworm-slim

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        iverilog \
        yosys \
        python3 \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

# Copy the project (RTL, testbench, web app, tools, Makefile).
COPY . /app

# Pre-compile the testbench so the first web run is fast and any syntax
# problem fails the image build immediately.
RUN mkdir -p sim/build runs \
    && iverilog -g2012 -Wall -o sim/build/tb_calib_spi.vvp \
        rtl/spi_engine.v \
        rtl/calib_spi_ctrl.v \
        tb/spi_slave_fixture.v \
        tb/tb_calib_spi.v

EXPOSE 8000

# The web server itself invokes iverilog/vvp per request; Yosys is available
# for the synthesis check (tools/yosys_check.sh).
CMD ["python3", "web/app.py", "--host", "0.0.0.0", "--port", "8000"]
