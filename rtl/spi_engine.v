//==============================================================================
// spi_engine.v
//
// Single-clock, synthesizable SPI master bit engine.
//   - SPI mode 0 : CPOL=0 (SCK idles low), CPHA=0
//                  MISO is sampled on the rising SCK edge
//                  MOSI is changed on the falling SCK edge (and at frame start)
//   - MSB first
//   - SCK frequency = CLK_HZ / (2 * SCK_HALF_CYCLES)
//     For clk = 50 MHz and SCK = 5 MHz : SCK_HALF_CYCLES = 5 (10 clk/bit)
//   - Frame length is variable (16 bits for the ADC, 24 bits for the table)
//   - TX frame is left aligned in tx_frame: the first bit is tx_frame[MAX_BITS-1]
//   - RX stream ends up right aligned in rx_frame (first received bit at the
//     highest occupied position), so for 24 bits the last byte is rx_frame[7:0]
//
// The engine only owns SCK/MOSI and the shift registers.  Chip selects and
// transaction sequencing are handled by calib_spi_ctrl so that the ADC and
// the calibration table share one SPI bus with mutually exclusive CS lines.
//==============================================================================
`timescale 1ns/1ps

module spi_engine #(
    parameter integer SCK_HALF_CYCLES = 5,   // clk cycles per SCK half period
    parameter integer MAX_BITS         = 24
) (
    input  wire                   clk,
    input  wire                   rst,        // synchronous active-high reset
    input  wire                   start,      // sampled when !busy (1 cycle pulse)
    input  wire [5:0]             nbits,       // frame length: 16 or 24
    input  wire [MAX_BITS-1:0]    tx_frame,    // left-aligned transmit frame
    output reg                    sck,         // SPI clock (mode 0, idle low)
    output reg                    mosi,         // SPI master-out / slave-in
    input  wire                   miso,        // SPI master-in / slave-out
    output reg  [MAX_BITS-1:0]    rx_frame,    // received frame (right aligned)
    output wire                   busy,
    output reg                    done         // 1-cycle pulse on last bit end
);

    localparam integer BIT_CYCLES = 2 * SCK_HALF_CYCLES; // clk cycles per bit

    reg [7:0]                 bcnt;     // 0 .. BIT_CYCLES-1 within a bit slot
    reg [5:0]                 bit_idx;   // number of the current bit (0 .. nbits-1)
    reg [MAX_BITS-1:0]        txr;
    reg                       busy_r;

    assign busy = busy_r;

    // Simulation-friendly initial state; the synchronous reset also clears all
    // state on the first clock edge after reset is asserted.
    initial begin
        sck     = 1'b0;
        mosi    = 1'b0;
        bcnt    = 8'd0;
        bit_idx = 6'd0;
        txr     = {MAX_BITS{1'b0}};
        rx_frame= {MAX_BITS{1'b0}};
        busy_r  = 1'b0;
        done    = 1'b0;
    end

    always @(posedge clk) begin
        if (rst) begin
            sck      <= 1'b0;
            mosi     <= 1'b0;
            bcnt     <= 8'd0;
            bit_idx  <= 6'd0;
            txr      <= {MAX_BITS{1'b0}};
            rx_frame <= {MAX_BITS{1'b0}};
            busy_r   <= 1'b0;
            done     <= 1'b0;
        end else begin
            done <= 1'b0;

            if (!busy_r) begin
                if (start) begin
                    //---- begin a new frame ------------------------------------
                    busy_r   <= 1'b1;
                    bcnt     <= 8'd0;
                    bit_idx  <= 6'd0;
                    txr      <= tx_frame;
                    rx_frame <= {MAX_BITS{1'b0}};
                    sck      <= 1'b0;                 // mode 0 idle level
                    mosi     <= tx_frame[MAX_BITS-1]; // drive first MSB
                end
            end else begin
                if (bcnt == BIT_CYCLES - 1) begin
                    //---- end of the current bit slot: SCK falls ---------------
                    sck <= 1'b0;

                    if (bit_idx == nbits - 6'd1) begin
                        // Last bit finished: report completion.
                        busy_r <= 1'b0;
                        done   <= 1'b1;
                    end else begin
                        bcnt    <= 8'd0;
                        bit_idx <= bit_idx + 6'd1;
                        // Shift the TX register and present the next bit on the
                        // falling SCK edge (mode 0 change edge).
                        txr     <= {txr[MAX_BITS-2:0], 1'b0};
                        mosi    <= txr[MAX_BITS-2];
                    end
                end else begin
                    bcnt <= bcnt + 8'd1;

                    if (bcnt == SCK_HALF_CYCLES - 1) begin
                        //---- mid-bit: SCK rises, sample MISO ------------------
                        sck      <= 1'b1;
                        rx_frame <= {rx_frame[MAX_BITS-2:0], miso};
                    end
                end
            end
        end
    end

endmodule
