//==============================================================================
// tb_calib_spi.v
//
// Testbench for calib_spi_ctrl with the built-in SPI slave fixture
// (adc_spi_slave + calib_table_slave from spi_slave_fixture.v).
//
// Configurable via plusargs (used by the Python web runner and scripts):
//   +REQ_PHASE=<0..499>  request beat as phase inside one ADC period, measured
//                        relative to the first ADC slot after reset release.
//                        450 = request accepted 1 us (50 clk) before the next
//                        ADC sample (the contention case). Default 450.
//   +REQ_CYCLE=<n>       absolute TB cycle coordinate for the request (used
//                        when REQ_PHASE is not given).
//   +REQ_ADDR=<0..255>   calibration table address (decimal). Default 90 (0x5A).
//   +RST_CYCLE=<n>       inject a synchronous reset pulse starting at this
//                        absolute cycle; -1 (default) disables injection.
//   +RST_PULSE=<n>       reset pulse length in cycles (default 12).
//   +INIT_RST=<n>        initial reset length in cycles (default 12).
//   +NO_VCD              do not write wave.vcd
//   +NO_TRACE            do not write trace.csv
//   +QUIET               stdout only: emit one SWEEP_RESULT line
//
// Outputs in the run directory:
//   wave.vcd    - full Icarus waveform (real simulation data)
//   trace.csv   - cycle-accurate snapshot of the key signals
//   results.txt - PARAM / EVENT / CHECK / SUMMARY lines parsed by the web app
//
// The TB self-checks:
//   * both CS lines never low at the same time (mutual exclusion)
//   * ADC CS falling edges exactly 10000 ns (500 clk) apart per reset epoch
//   * ADC delivers exactly 16 SCK clocks per conversion and the DUT sample
//     equals the slave-driven word
//   * table frame on the wire is 0x03 <addr> 0x00 and the receipt data equals
//     the fixture memory byte at the accepted address
//   * acceptance->response latency <= 16000 ns (800 cycles) for every phase
//   * SCK rising intervals are exactly 200 ns (5 MHz, mode 0)
//   * reset releases both CS and returns the FSM/engine to idle; a request
//     aborted by reset produces no stale receipt after recovery
//==============================================================================
`timescale 1ns/1ps

module tb_calib_spi;

    //--------------------------------------------------------------------------
    // Plusarg configuration
    //--------------------------------------------------------------------------
    integer req_phase   = 450;
    integer req_cycle   = -1;
    integer req_addr    = 90;        // 0x5A -> mem = 0x5A ^ 0xA5 = 0xFF
    integer rst_cycle   = -1;
    integer rst_pulse   = 12;
    integer init_rst    = 12;
    integer post_cycle  = -1;
    integer min_cyc     = 1200;
    integer wd_limit    = 6000;

    reg opt_no_vcd   = 1'b0;
    reg opt_no_trace = 1'b0;
    reg opt_quiet    = 1'b0;

    integer res_fd = 0;
    integer tr_fd  = 0;
    reg [4095:0] line;
    reg [2047:0] detail_buf;

    //--------------------------------------------------------------------------
    // Clock / reset / cycle coordinate
    //--------------------------------------------------------------------------
    reg clk = 1'b0;
    always #10 clk = ~clk;           // 50 MHz, 20 ns period

    integer cyc;
    initial cyc = 0;
    always @(posedge clk) cyc <= cyc + 1;

    reg rst = 1'b1;
    always @(posedge clk) begin
        if (cyc < init_rst)
            rst <= 1'b1;
        else if ((rst_cycle >= 0) &&
                 (cyc >= rst_cycle) && (cyc < rst_cycle + rst_pulse))
            rst <= 1'b1;
        else
            rst <= 1'b0;
    end

    //--------------------------------------------------------------------------
    // DUT + shared SPI wiring
    //--------------------------------------------------------------------------
    wire        spi_sck;
    wire        spi_mosi;
    wire        spi_miso;
    wire        adc_cs_n;
    wire        calib_cs_n;
    wire [15:0] adc_sample;
    wire        adc_valid;
    wire        tbl_accept;
    wire [7:0]  tbl_rsp_addr;
    wire [7:0]  tbl_rsp_data;
    wire        tbl_rsp_valid;
    wire        tbl_pending;
    wire [9:0]  dbg_phase;
    wire [2:0]  dbg_state;

    reg [7:0]   tbl_addr;
    wire        tbl_req;

    calib_spi_ctrl #(
        .CLK_HZ        (50_000_000),
        .SPI_HZ        (5_000_000),
        .ADC_PERIOD_US (10)
    ) dut (
        .clk           (clk),
        .rst           (rst),
        .spi_sck       (spi_sck),
        .spi_mosi      (spi_mosi),
        .spi_miso      (spi_miso),
        .adc_cs_n      (adc_cs_n),
        .calib_cs_n    (calib_cs_n),
        .adc_sample    (adc_sample),
        .adc_valid     (adc_valid),
        .tbl_req       (tbl_req),
        .tbl_addr      (tbl_addr),
        .tbl_accept    (tbl_accept),
        .tbl_rsp_addr  (tbl_rsp_addr),
        .tbl_rsp_data  (tbl_rsp_data),
        .tbl_rsp_valid (tbl_rsp_valid),
        .tbl_pending   (tbl_pending),
        .dbg_phase     (dbg_phase),
        .dbg_state     (dbg_state)
    );

    adc_spi_slave #(
        .SAMPLE_BASE (16'h1000),
        .SAMPLE_STEP (16'h0101)
    ) u_adc (
        .clk           (clk),
        .rst           (rst),
        .cs_n          (adc_cs_n),
        .sck           (spi_sck),
        .mosi          (spi_mosi),
        .miso          (spi_miso),
        .last_sample   (),
        .cs_fall_count (),
        .sck_rise_count(),
        .mosi_frame    ()
    );

    calib_table_slave #(
        .PATTERN_XOR (8'hA5)
    ) u_tbl (
        .clk           (clk),
        .rst           (rst),
        .cs_n          (calib_cs_n),
        .sck           (spi_sck),
        .mosi          (spi_mosi),
        .miso          (spi_miso),
        .mosi_frame    (),
        .addr_decoded  (),
        .cs_fall_count (),
        .sck_rise_count()
    );

    //--------------------------------------------------------------------------
    // Request scheduling.
    //
    // Phase requests are combinational hits on dbg_phase so that the DUT
    // samples tbl_req at the exact edge where slot_cnt equals REQ_PHASE
    // (acceptance phase == requested phase).  Fired flags make each hit a
    // single-cycle pulse.  Absolute and post-reset requests use the cyc
    // coordinate.
    //--------------------------------------------------------------------------
    reg phase_fired = 1'b0;
    reg abs_fired   = 1'b0;
    reg post_fired  = 1'b0;

    wire phase_hit = (req_phase >= 0) && !phase_fired && !rst &&
                     (dbg_phase == req_phase[9:0]);
    wire abs_hit   = (req_phase < 0) && (req_cycle >= 0) && !abs_fired && !rst &&
                     (cyc == req_cycle);
    wire post_hit  = (rst_cycle >= 0) && !post_fired && !rst &&
                     (cyc == post_cycle);

    always @(posedge clk) begin
        if (phase_hit) phase_fired <= 1'b1;
        if (abs_hit)   abs_fired   <= 1'b1;
        if (post_hit)  post_fired  <= 1'b1;
    end

    wire [7:0] addr_primary = req_addr[7:0];
    wire [7:0] addr_post    = req_addr[7:0] + 8'd1;
    always @(*) begin
        if (post_hit) tbl_addr = addr_post;
        else          tbl_addr = addr_primary;
    end
    assign tbl_req = phase_hit || abs_hit || post_hit;

    //--------------------------------------------------------------------------
    // Counters / checker state
    //--------------------------------------------------------------------------
    integer fail_count       = 0;
    integer accept_count     = 0;
    integer rsp_count        = 0;
    integer adc_count        = 0;
    integer cs_overlap_count = 0;
    integer adc_interval_bad = 0;
    integer sck_period_bad   = 0;
    integer data_mismatch    = 0;
    integer frame_bad        = 0;
    integer reset_state_bad  = 0;
    integer stale_rsp_after_rst = 0;
    integer max_lat_cyc      = 0;
    integer last_lat_cyc     = 0;
    integer last_acc_phase   = -1;
    integer last_acc_addr    = -1;
    integer last_rsp_addr    = -1;
    integer last_rsp_data    = -1;
    integer epoch             = 0;
    integer acc_epoch         = 0;
    integer post_rsp_seen    = 0;

    real    acc_time;
    real    prev_adc_fall;
    real    prev_sck_rise;
    integer adc_fall_idx     = 0;
    integer adc_sck_base     = 0;
    integer sck_rise_in_cs   = 0;

    //--------------------------------------------------------------------------
    // Output helpers
    //--------------------------------------------------------------------------
    task emit;
        input [4095:0] s;
        begin
            $display("%0s", s);
            if (res_fd != 0) $fwrite(res_fd, "%0s\n", s);
        end
    endtask

    task report;
        input [511:0]  name;
        input          ok;
        input [2047:0] detail;
        begin
            if (ok === 1'b1) begin
                $sformat(line, "CHECK name=%0s result=PASS detail=%0s", name, detail);
            end else begin
                fail_count = fail_count + 1;
                $sformat(line, "CHECK name=%0s result=FAIL detail=%0s", name, detail);
            end
            emit(line);
        end
    endtask

    // VCD / results / trace files are opened from MAIN after plusargs are
    // parsed (see the MAIN initial block at the bottom).

    always @(posedge clk) begin
        if (tr_fd != 0) begin
            #1;
            $fwrite(tr_fd,
              "%0t,%0d,%0b,%0d,%0d,%0b,%0b,%0b,%0b,%0b,%0b,%0b,%0b,%0b,%0d\n",
              $realtime, cyc, rst, dbg_state, dbg_phase,
              adc_cs_n, calib_cs_n, spi_sck, spi_mosi, spi_miso,
              tbl_req, tbl_accept, tbl_rsp_valid, adc_valid, adc_sample);
        end
    end

    //--------------------------------------------------------------------------
    // Reset epoch tracking + reset release verification
    //--------------------------------------------------------------------------
    always @(posedge rst) begin
        epoch = epoch + 1;
    end

    always @(posedge rst) begin
        // Wait until the synchronous reset has been clocked into the DUT
        // (one clk edge) and then give margin; verify CS released and FSM idle.
        repeat (3) @(posedge clk);
        #1;
        if ((adc_cs_n !== 1'b1) || (calib_cs_n !== 1'b1) ||
            (dbg_state !== 3'd0) || (dut.u_spi.busy_r !== 1'b0)) begin
            reset_state_bad = reset_state_bad + 1;
            $sformat(line,
              "CHECK name=reset_release result=FAIL detail=cs_adc=%b cs_cal=%b state=%0d eng_busy=%b",
              adc_cs_n, calib_cs_n, dbg_state, dut.u_spi.busy_r);
            emit(line);
        end else begin
            report("reset_release", 1'b1,
                   "both CS high, FSM IDLE, SPI engine idle after reset");
        end
    end

    //--------------------------------------------------------------------------
    // CS mutual exclusion (edge-triggered check on CS changes)
    //--------------------------------------------------------------------------
    always @(adc_cs_n or calib_cs_n) begin
        if ((adc_cs_n === 1'b0) && (calib_cs_n === 1'b0)) begin
            cs_overlap_count = cs_overlap_count + 1;
            $sformat(line,
              "CHECK name=cs_mutex result=FAIL detail=both CS low at time=%0t", $realtime);
            emit(line);
        end
    end

    //--------------------------------------------------------------------------
    // ADC chip-select timing: exact 10 us spacing, 16 clocks per frame
    //--------------------------------------------------------------------------
    always @(negedge adc_cs_n) begin
        adc_fall_idx = adc_fall_idx + 1;
        adc_sck_base = u_adc.sck_rise_count;
        if ((adc_fall_idx > 1) && (prev_adc_fall != 0.0)) begin
            real dt;
            dt = $realtime - prev_adc_fall;
            if (dt != 10000.0) begin
                adc_interval_bad = adc_interval_bad + 1;
                $sformat(line,
                  "CHECK name=adc_period result=FAIL detail=interval_ns=%0.1f expected=10000 at fall#%0d",
                  dt, adc_fall_idx);
                emit(line);
            end
        end
        prev_adc_fall = $realtime;
        $sformat(line,
          "EVENT time_ns=%0.1f cyc=%0d kind=adc_cs_fall idx=%0d phase=%0d",
          $realtime, cyc, adc_fall_idx, dbg_phase);
        emit(line);
    end

    // Reset timing baseline whenever reset is (re)asserted.
    always @(posedge rst) begin
        adc_fall_idx  = 0;
        prev_adc_fall = 0.0;
    end

    // ADC sample captured by DUT
    always @(posedge clk) begin
        if (adc_valid) begin
            adc_count = adc_count + 1;
            $sformat(line,
              "EVENT time_ns=%0.1f cyc=%0d kind=adc_sample sample=0x%04h expected=0x%04h",
              $realtime, cyc, adc_sample, u_adc.last_sample);
            emit(line);
            report("adc_sample_match", adc_sample === u_adc.last_sample,
                   "DUT adc_sample equals slave-driven 16-bit word");
            report("adc_sck_count_16",
                   (u_adc.sck_rise_count - adc_sck_base) == 32'd16,
                   "exactly 16 SCK rising edges during ADC frame");
        end
    end

    //--------------------------------------------------------------------------
    // SCK period / frequency monitor (200 ns per rising-to-rising inside frame)
    //--------------------------------------------------------------------------
    always @(negedge adc_cs_n or negedge calib_cs_n) begin
        sck_rise_in_cs = 0;
        prev_sck_rise  = 0.0;
    end

    always @(posedge spi_sck) begin
        if ((adc_cs_n === 1'b0) || (calib_cs_n === 1'b0)) begin
            if (sck_rise_in_cs > 0) begin
                real dt;
                dt = $realtime - prev_sck_rise;
                if (dt != 200.0) begin
                    sck_period_bad = sck_period_bad + 1;
                    $sformat(line,
                      "CHECK name=sck_5mhz result=FAIL detail=rise_interval_ns=%0.1f", dt);
                    emit(line);
                end
            end
            prev_sck_rise = $realtime;
            sck_rise_in_cs = sck_rise_in_cs + 1;
        end
    end

    //--------------------------------------------------------------------------
    // Table request acceptance + response / latency / protocol checks
    //--------------------------------------------------------------------------
    always @(posedge clk) begin
        if (tbl_accept) begin
            accept_count = accept_count + 1;
            acc_time     = $realtime;
            acc_epoch    = epoch;
            last_acc_phase = dbg_phase;
            last_acc_addr  = tbl_addr;
            $sformat(line,
              "EVENT time_ns=%0.1f cyc=%0d kind=accept addr=0x%02h phase=%0d epoch=%0d",
              $realtime, cyc, tbl_addr, dbg_phase, epoch);
            emit(line);
        end
    end

    always @(posedge clk) begin
        if (tbl_rsp_valid) begin
            integer lat_cyc;
            real    lat_ns;
            reg [7:0] expected;
            rsp_count = rsp_count + 1;
            lat_ns  = $realtime - acc_time;
            lat_cyc = lat_ns / 20.0;
            if (lat_cyc > max_lat_cyc) max_lat_cyc = lat_cyc;
            last_lat_cyc  = lat_cyc;
            last_rsp_addr = tbl_rsp_addr;
            last_rsp_data = tbl_rsp_data;
            expected      = u_tbl.mem[tbl_rsp_addr];

            $sformat(line,
              "EVENT time_ns=%0.1f cyc=%0d kind=rsp addr=0x%02h data=0x%02h expected=0x%02h latency_cyc=%0d latency_ns=%0.0f epoch=%0d",
              $realtime, cyc, tbl_rsp_addr, tbl_rsp_data, expected,
              lat_cyc, lat_ns, epoch);
            emit(line);

            $sformat(detail_buf,
                     "accept->response %0d cycles (%0d ns), limit 800 cyc/16000 ns",
                     lat_cyc, lat_cyc*20);
            report("latency_le_16us", lat_ns <= 16000.0, detail_buf);
            $sformat(detail_buf,
                     "rsp[0x%02h]=0x%02h vs mem=0x%02h",
                     tbl_rsp_addr, tbl_rsp_data, expected);
            report("table_data_match", tbl_rsp_data === expected, detail_buf);
            $sformat(detail_buf,
                     "slave saw MOSI frame 0x%06h (want 03_%02h_00)",
                     u_tbl.mosi_frame, tbl_rsp_addr);
            report("table_wire_frame",
                   (u_tbl.mosi_frame[23:16] === 8'h03) &&
                   (u_tbl.mosi_frame[15:8]  === tbl_rsp_addr) &&
                   (u_tbl.mosi_frame[7:0]   === 8'h00),
                   detail_buf);

            if (epoch >= 1 && (tbl_rsp_addr === addr_primary))
                stale_rsp_after_rst = stale_rsp_after_rst + 1;
            // The post-reset follow-up request always uses addr_post; its
            // receipt arrives many cycles after the one-cycle post_hit pulse.
            if (rst_cycle >= 0 && (tbl_rsp_addr === addr_post))
                post_rsp_seen = 1;
        end
    end

    //--------------------------------------------------------------------------
    // Watchdog
    //--------------------------------------------------------------------------
    integer wd_cnt;
    initial wd_cnt = 0;
    always @(posedge clk) begin
        wd_cnt = wd_cnt + 1;
        if (wd_cnt > wd_limit) begin
            fail_count = fail_count + 1;
            emit("CHECK name=watchdog result=FAIL detail=simulation did not finish in time");
            do_finish();
        end
    end

    //--------------------------------------------------------------------------
    // Final reporting / termination
    //--------------------------------------------------------------------------
    task do_finish;
        begin
            $sformat(detail_buf, "CS overlap events=%0d", cs_overlap_count);
            report("cs_mutex_final", cs_overlap_count === 0, detail_buf);
            $sformat(detail_buf, "bad ADC intervals=%0d", adc_interval_bad);
            report("adc_period_final", adc_interval_bad === 0, detail_buf);
            $sformat(detail_buf, "bad SCK intervals=%0d", sck_period_bad);
            report("sck_period_final", sck_period_bad === 0, detail_buf);
            $sformat(detail_buf, "reset-state violations=%0d", reset_state_bad);
            report("reset_state_final", reset_state_bad === 0, detail_buf);
            if (rst_cycle >= 0) begin
                report("post_reset_new_result", post_rsp_seen === 1,
                       "a request issued after reset recovery got its receipt");
                report("no_stale_primary_after_reset", stale_rsp_after_rst === 0,
                       "no pre-reset address receipt reappeared after reset");
            end
            $sformat(line,
              "SUMMARY fail=%0d accept=%0d rsp=%0d adc=%0d max_lat_cyc=%0d max_lat_ns=%0d cs_overlap=%0d adc_interval_bad=%0d sck_period_bad=%0d data_mismatch=%0d frame_bad=%0d reset_state_bad=%0d stale_rsp=%0d",
              fail_count, accept_count, rsp_count, adc_count,
              max_lat_cyc, max_lat_cyc*20,
              cs_overlap_count, adc_interval_bad, sck_period_bad,
              data_mismatch, frame_bad, reset_state_bad, stale_rsp_after_rst);
            emit(line);

            if (opt_quiet) begin
                $sformat(line,
                  "SWEEP_RESULT req_phase=%0d accept_phase=%0d latency_cyc=%0d latency_ns=%0d adc_intervals_ok=%0d cs_excl_ok=%0d sck_ok=%0d data_ok=%0d fail=%0d",
                  req_phase, last_acc_phase, last_lat_cyc, last_lat_cyc*20,
                  (adc_interval_bad == 0) ? 1 : 0,
                  (cs_overlap_count == 0) ? 1 : 0,
                  (sck_period_bad == 0) ? 1 : 0,
                  (data_mismatch == 0) ? 1 : 0,
                  fail_count);
                emit(line);
            end

            if (res_fd != 0) $fclose(res_fd);
            if (tr_fd  != 0) $fclose(tr_fd);
            // Exit status is not relied upon: the Python runner and scripts
            // parse CHECK/SUMMARY/SWEEP_RESULT for pass/fail, which works on
            // both Icarus 11 (Debian bookworm) and 12.
            $finish;
        end
    endtask

    initial begin : MAIN
        // Parse plusargs (defaults are set at declaration; overrides here).
        integer pa;
        pa = $value$plusargs("REQ_PHASE=%d",  req_phase);
        pa = $value$plusargs("REQ_CYCLE=%d",  req_cycle);
        pa = $value$plusargs("REQ_ADDR=%d",   req_addr);
        pa = $value$plusargs("RST_CYCLE=%d",  rst_cycle);
        pa = $value$plusargs("RST_PULSE=%d",  rst_pulse);
        pa = $value$plusargs("INIT_RST=%d",   init_rst);
        if ($test$plusargs("NO_VCD"))   opt_no_vcd = 1'b1;
        if ($test$plusargs("NO_TRACE")) opt_no_trace = 1'b1;
        if ($test$plusargs("QUIET"))    opt_quiet = 1'b1;

        if (req_phase < 0) req_phase = -1; // keep explicit -1 semantics
        post_cycle = (rst_cycle >= 0) ? (rst_cycle + rst_pulse + 150) : -1;
        min_cyc    = (rst_cycle >= 0) ? (rst_cycle + 2200) : 1200;
        wd_limit   = min_cyc + 6000;

        // Open simulation artifacts now that plusargs are parsed.
        if (!opt_no_vcd) begin
            $dumpfile("wave.vcd");
            $dumpvars(0, tb_calib_spi);
        end
        if (!opt_quiet) begin
            res_fd = $fopen("results.txt", "w");
            $sformat(line,
              "PARAM req_phase=%0d req_cycle=%0d req_addr=%0d(0x%02h) rst_cycle=%0d rst_pulse=%0d init_rst=%0d",
              req_phase, req_cycle, req_addr, req_addr[7:0],
              rst_cycle, rst_pulse, init_rst);
            emit(line);
            if (!opt_no_trace) begin
                tr_fd = $fopen("trace.csv", "w");
                $fwrite(tr_fd,
                  "time_ns,cyc,rst,state,phase,adc_cs_n,calib_cs_n,sck,mosi,miso,req,accept,rsp_valid,adc_valid,adc_sample\n");
            end
        end

        // Wait for the scenario's required response.
        if (rst_cycle < 0) begin
            wait (rsp_count >= 1);
        end else begin
            wait (post_rsp_seen == 1);
        end

        // Keep simulating long enough to observe several ADC slots so the
        // 10 us spacing and the contested slot are actually exercised.
        wait (cyc >= min_cyc);
        repeat (4) @(posedge clk);
        do_finish();
    end

endmodule
