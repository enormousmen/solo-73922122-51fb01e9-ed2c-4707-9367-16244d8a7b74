//==============================================================================
// spi_slave_fixture.v
//
// Built-in SPI slave models for the controller testbench:
//   * adc_spi_slave      : 16-bit ADC.  On every ADC chip-select fall it loads
//                          the next deterministic 16-bit sample and shifts it
//                          out MSB first in SPI mode 0 (MISO updated on SCK
//                          falling edges, sampled by the master on rising).
//   * calib_table_slave  : 256-byte calibration table.  Accepts the 0x03 READ
//                          command + 8-bit address and returns mem[addr] as the
//                          third byte of the 24-bit frame.  The address is
//                          decoded from the MOSI stream on the fly, so the test
//                          genuinely checks the wire protocol.  Table contents
//                          are mem[i] = i ^ PATTERN_XOR (default 0xA5).
//
// Both slaves tri-state their MISO output when their CS is inactive, so the
// two instances can share one `spi_miso` wire exactly like real hardware.
//
// This file is simulation-only; it is NOT part of the Yosys synthesis set.
//==============================================================================
`timescale 1ns/1ps

// -----------------------------------------------------------------------------
// 16-bit ADC slave
// -----------------------------------------------------------------------------
module adc_spi_slave #(
    parameter [15:0] SAMPLE_BASE = 16'h1000,
    parameter [15:0] SAMPLE_STEP = 16'h0101
) (
    input  wire        clk,
    input  wire        rst,
    input  wire        cs_n,
    input  wire        sck,
    input  wire        mosi,
    inout  wire        miso,

    output reg  [15:0] last_sample,    // word driven on the latest CS fall
    output reg  [31:0] cs_fall_count,
    output reg  [31:0] sck_rise_count,
    output reg  [15:0] mosi_frame      // last 16 MOSI bits received
);

    reg [15:0] txr;
    reg        miso_drv;
    reg [15:0] seq;
    reg [15:0] rxr;

    assign miso = cs_n ? 1'bz : miso_drv;

    initial begin
        txr            = 16'h0000;
        miso_drv       = 1'b0;
        seq            = 16'd0;
        rxr            = 16'h0000;
        last_sample    = SAMPLE_BASE;
        cs_fall_count  = 32'd0;
        sck_rise_count = 32'd0;
        mosi_frame     = 16'h0000;
    end

    // Reset the conversion sequence.
    always @(posedge clk) begin
        if (rst) begin
            seq            <= 16'd0;
            last_sample    <= SAMPLE_BASE;
            cs_fall_count  <= 32'd0;
            sck_rise_count <= 32'd0;
            mosi_frame     <= 16'h0000;
            rxr            <= 16'h0000;
            txr            <= 16'h0000;
            miso_drv       <= 1'b0;
        end
    end

    // New conversion selected: load the next deterministic sample and present
    // its MSB immediately (the master's first MISO sample is many cycles later).
    always @(negedge cs_n) begin
        reg [15:0] word;
        word = SAMPLE_BASE + (seq * SAMPLE_STEP);
        seq           <= seq + 16'd1;
        last_sample   <= word;
        txr           <= word;
        miso_drv      <= word[15];
        cs_fall_count <= cs_fall_count + 32'd1;
        rxr           <= 16'h0000;
    end

    // Sample MOSI on SCK rising (mode 0 slave receive).
    always @(posedge sck) begin
        if (!cs_n) begin
            rxr            <= {rxr[14:0], mosi};
            sck_rise_count <= sck_rise_count + 32'd1;
        end
    end

    // Shift MISO on SCK falling (mode 0 slave transmit change edge).
    always @(negedge sck) begin
        if (!cs_n) begin
            txr      <= {txr[14:0], 1'b0};
            miso_drv <= txr[14];   // next bit after the one currently on MSB
        end
    end

    // Latch the received MOSI frame when CS rises.
    always @(posedge cs_n) begin
        mosi_frame <= rxr;
    end

endmodule

// -----------------------------------------------------------------------------
// 256-byte calibration table slave (READ command 0x03, 8-bit address, 1 data)
// -----------------------------------------------------------------------------
module calib_table_slave #(
    parameter [7:0] PATTERN_XOR = 8'hA5
) (
    input  wire        clk,
    input  wire        rst,
    input  wire        cs_n,
    input  wire        sck,
    input  wire        mosi,
    inout  wire        miso,

    output reg  [23:0] mosi_frame,    // last complete 24-bit MOSI frame
    output reg  [7:0]  addr_decoded,   // address decoded from bytes 1..2
    output reg  [31:0] cs_fall_count,
    output reg  [31:0] sck_rise_count
);

    reg [7:0]  mem [0:255];
    integer    i;

    reg [23:0] rxr;
    reg [23:0] txr;
    reg        miso_drv;
    reg [5:0]  rise_cnt;

    assign miso = cs_n ? 1'bz : miso_drv;

    // Deterministic calibration table: mem[a] = a XOR PATTERN_XOR.
    initial begin
        for (i = 0; i < 256; i = i + 1)
            mem[i] = i[7:0] ^ PATTERN_XOR;
        rxr            = 24'h000000;
        txr            = 24'h000000;
        miso_drv       = 1'b0;
        rise_cnt       = 6'd0;
        mosi_frame     = 24'h000000;
        addr_decoded   = 8'h00;
        cs_fall_count  = 32'd0;
        sck_rise_count = 32'd0;
    end

    always @(posedge clk) begin
        if (rst) begin
            rxr            <= 24'h000000;
            txr            <= 24'h000000;
            miso_drv       <= 1'b0;
            rise_cnt       <= 6'd0;
            mosi_frame     <= 24'h000000;
            addr_decoded   <= 8'h00;
            cs_fall_count  <= 32'd0;
            sck_rise_count <= 32'd0;
        end
    end

    // Transaction start: first 16 MISO bits are dummy (command/address phase).
    always @(negedge cs_n) begin
        rxr           <= 24'h000000;
        rise_cnt      <= 6'd0;
        txr           <= 24'h000000;
        miso_drv      <= 1'b0;
        cs_fall_count <= cs_fall_count + 32'd1;
    end

    // Receive MOSI on rising SCK; decode the address after the 16th rising.
    always @(posedge sck) begin
        if (!cs_n) begin
            rxr            <= {rxr[22:0], mosi};
            rise_cnt       <= rise_cnt + 6'd1;
            sck_rise_count <= sck_rise_count + 32'd1;
            if (rise_cnt == 6'd15)
                addr_decoded <= {rxr[6:0], mosi};
        end
    end

    // Transmit MISO on falling SCK.  After the 16th rising edge (end of the
    // address byte) the following falling edge loads mem[addr] as byte 3.
    always @(negedge sck) begin
        if (!cs_n) begin
            if (rise_cnt == 6'd16) begin
                txr      <= {mem[addr_decoded], 16'h0000};
                miso_drv <= mem[addr_decoded][7];
            end else begin
                txr      <= {txr[22:0], 1'b0};
                miso_drv <= txr[22];
            end
        end
    end

    // Freeze the received command/address/dummy frame at CS rise.
    always @(posedge cs_n) begin
        mosi_frame <= rxr;
    end

endmodule
