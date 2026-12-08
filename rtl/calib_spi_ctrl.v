//==============================================================================
// calib_spi_ctrl.v
//
// Single-clock controller that shares ONE SPI bus between:
//   1) an ADC, read every ADC_PERIOD_US (default 10 us = 500 clk @50 MHz),
//      16 bits per conversion, CS asserted at the exact slot boundary;
//   2) a calibration table (SPI EEPROM-like slave), read with
//      command 0x03 + 8-bit address + 1 read data byte  (24 SCK bits).
//
// Timing assumptions / parameters
//   clk      = 50 MHz (20 ns)
//   SPI      = 5 MHz  -> SCK half period = 5 clk cycles (10 clk/bit)
//   SPI mode 0, MSB first (see spi_engine.v)
//
// Arbitration policy (the important part)
//   * The ADC schedule is a free-running 500-cycle slot counter started from
//     the first clock edge after reset release.  The ADC has top priority and
//     its CS/sample edge is never delayed.
//   * A table request is accepted in the same cycle it is presented whenever
//     no previous table result is outstanding (tbl_accept is combinational).
//     The requested address is latched at acceptance; the returned byte is the
//     table value at that latched address.
//   * Acceptance only latches the request.  The actual SPI transaction starts
//     from IDLE only when the whole 24-bit table frame (plus CS setup/hold)
//     can finish before the next ADC slot.  Otherwise it is postponed until
//     after the next ADC conversion.  Hence a request arriving 1 us (50 clk)
//     before an ADC slot is accepted immediately but does NOT steal the bus
//     from the punctual ADC sample.
//   * Worst-case acceptance->response latency for every request phase in one
//     500-cycle period is about 13.4 us (verified by the phase sweep), below
//     the 16 us limit.
//
// Reset
//   Synchronous active-high rst aborts every transfer: the engine is reset,
//     both chip selects are released (high), pending/response state cleared.
//     After recovery only requests accepted afterwards can produce results.
//
// The module is written in synthesizable Verilog-2001 and contains no latches
// (every state register is fully assigned under reset and in every branch).
//==============================================================================
`timescale 1ns/1ps

module calib_spi_ctrl #(
    parameter integer CLK_HZ        = 50_000_000,
    parameter integer SPI_HZ        = 5_000_000,
    parameter integer ADC_PERIOD_US = 10,
    parameter integer CS_SETUP      = 2,   // clk cycles CS low before engine start
    parameter integer CS_HOLD       = 2,   // clk cycles CS kept low after last bit
    parameter integer FIT_MARGIN    = 4    // extra idle cycles before an ADC slot
) (
    input  wire        clk,

    // Synchronous active-high reset.  When asserted it aborts transfers and
    // releases both chip selects.
    input  wire        rst,

    // Shared SPI bus (single engine, two slaves on separate CS lines)
    output wire        spi_sck,
    output wire        spi_mosi,
    input  wire        spi_miso,

    // Chip selects, active low, mutually exclusive
    output reg         adc_cs_n,       // ADC chip select
    output reg         calib_cs_n,     // calibration table chip select

    // ADC sample stream (one 16-bit sample every 10 us)
    output reg  [15:0] adc_sample,
    output reg         adc_valid,      // 1-cycle pulse when a sample is latched

    // Calibration table read request / response
    input  wire        tbl_req,        // request pulse (sampled at a clk edge)
    input  wire [7:0]  tbl_addr,       // table address, valid with tbl_req
    output wire        tbl_accept,     // high in the cycle a request is accepted
    output reg  [7:0]  tbl_rsp_addr,   // address of the returned table byte
    output reg  [7:0]  tbl_rsp_data,   // table byte at the accepted address
    output reg         tbl_rsp_valid,  // 1-cycle response pulse
    output wire        tbl_pending,    // a request is accepted but not yet answered

    // Debug / observation
    output wire [9:0]  dbg_phase,      // ADC slot phase 0..ADC_PERIOD-1
    output wire [2:0]  dbg_state       // controller FSM state
);

    //--------------------------------------------------------------------------
    // Derived timing constants
    //--------------------------------------------------------------------------
    localparam integer SCK_HALF     = CLK_HZ / (2 * SPI_HZ);          // 5
    localparam integer BIT_CYCLES   = 2 * SCK_HALF;                    // 10
    localparam integer ADC_PERIOD   = (CLK_HZ / 1_000_000) * ADC_PERIOD_US; // 500
    localparam integer ADC_BITS     = 16;
    localparam integer TBL_BITS     = 24;

    // Cycle cost of a table transaction from the IDLE decision edge to the
    // edge on which the FSM is back in IDLE and can arbitrate again:
    //   CS_SETUP countdown + registered start sample ....... CS_SETUP + 2
    //   24 bit slots ........................................ TBL_BITS*BIT_CYCLES
    //   one edge to observe engine.done ..................... +1
    //   CS_HOLD countdown + terminal edge .................... CS_HOLD + 1
    //   one edge until IDLE is sampled by the next decision . +1
    localparam integer TBL_OCC      = CS_SETUP + CS_HOLD
                                    + TBL_BITS * BIT_CYCLES + 5;      // 249

    // A table start at slot phase p (slot_cnt == p at the decision edge) has
    // the next ADC slot at phase 0, i.e. ADC_PERIOD-p edges later.  Start
    // only if the table transaction (plus margin) is fully done by then.
    localparam integer TBL_FIT_PHASE = ADC_PERIOD - TBL_OCC - FIT_MARGIN; // 247

    // FSM states
    localparam [2:0] S_IDLE       = 3'd0,
                     S_ADC_SETUP  = 3'd1,
                     S_ADC_XFER   = 3'd2,
                     S_ADC_HOLD   = 3'd3,
                     S_TBL_SETUP  = 3'd4,
                     S_TBL_XFER   = 3'd5,
                     S_TBL_HOLD   = 3'd6;

    //--------------------------------------------------------------------------
    // Free-running ADC slot phase counter.
    //
    // While rst is asserted it is held at 0.  At the first clock edge where
    // rst is sampled low, the FSM (in IDLE, reset value) sees slot_cnt==0 and
    // starts the first ADC conversion "on the first beat after reset exit".
    // The counter then wraps 499->0 every 500 edges, so ADC start decision
    // edges are exactly ADC_PERIOD cycles apart forever.
    //--------------------------------------------------------------------------
    reg [9:0] slot_cnt;
    assign dbg_phase = slot_cnt;

    always @(posedge clk) begin
        if (rst)
            slot_cnt <= 10'd0;
        else if (slot_cnt == ADC_PERIOD[9:0] - 10'd1)
            slot_cnt <= 10'd0;
        else
            slot_cnt <= slot_cnt + 10'd1;
    end

    //--------------------------------------------------------------------------
    // Table request acceptance (same-cycle, single outstanding request)
    //--------------------------------------------------------------------------
    reg        tbl_pending_r;
    reg [7:0]  accept_addr;

    wire accept_now = tbl_req && !tbl_pending_r;
    assign tbl_accept  = accept_now;
    assign tbl_pending = tbl_pending_r;

    always @(posedge clk) begin
        if (rst) begin
            tbl_pending_r <= 1'b0;
            accept_addr   <= 8'd0;
        end else if (accept_now) begin
            // Accept on the spot and remember the address at acceptance time.
            tbl_pending_r <= 1'b1;
            accept_addr   <= tbl_addr;
        end else if (tbl_rsp_valid) begin
            // Response is being presented this cycle; clear outstanding flag.
            tbl_pending_r <= 1'b0;
        end
    end

    //--------------------------------------------------------------------------
    // Shared SPI engine
    //--------------------------------------------------------------------------
    reg         eng_start;
    reg [5:0]   eng_nbits;
    reg [23:0]  eng_tx;
    wire [23:0] eng_rx;
    wire        eng_busy;
    wire        eng_done;
    wire        eng_sck;
    wire        eng_mosi;

    spi_engine #(
        .SCK_HALF_CYCLES (SCK_HALF),
        .MAX_BITS        (24)
    ) u_spi (
        .clk       (clk),
        .rst       (rst),
        .start     (eng_start),
        .nbits     (eng_nbits),
        .tx_frame  (eng_tx),
        .sck       (eng_sck),
        .mosi      (eng_mosi),
        .miso      (spi_miso),
        .rx_frame  (eng_rx),
        .busy      (eng_busy),
        .done      (eng_done)
    );

    assign spi_sck  = eng_sck;
    assign spi_mosi = eng_mosi;

    //--------------------------------------------------------------------------
    // Arbitration / transaction FSM
    //--------------------------------------------------------------------------
    reg [2:0] state;
    reg [7:0] dly;
    reg [15:0] adc_data_cap;
    reg [7:0]  tbl_data_cap;

    assign dbg_state = state;

    // Initial values for clean simulation waveforms; synchronous reset below
    // is the authoritative reset path and is also used by synthesis.
    initial begin
        state         = S_IDLE;
        dly           = 8'd0;
        adc_cs_n      = 1'b1;
        calib_cs_n    = 1'b1;
        adc_sample    = 16'd0;
        adc_valid     = 1'b0;
        tbl_rsp_addr  = 8'd0;
        tbl_rsp_data  = 8'd0;
        tbl_rsp_valid = 1'b0;
        adc_data_cap  = 16'd0;
        tbl_data_cap  = 8'd0;
        eng_start     = 1'b0;
        eng_nbits     = 6'd16;
        eng_tx        = 24'd0;
        slot_cnt      = 10'd0;
        tbl_pending_r = 1'b0;
        accept_addr   = 8'd0;
    end

    always @(posedge clk) begin
        if (rst) begin
            state         <= S_IDLE;
            dly           <= 8'd0;
            eng_start     <= 1'b0;
            eng_nbits     <= 6'd16;
            eng_tx        <= 24'd0;
            adc_cs_n      <= 1'b1;   // release ADC CS
            calib_cs_n    <= 1'b1;   // release table CS
            adc_sample    <= 16'd0;
            adc_valid     <= 1'b0;
            tbl_rsp_addr  <= 8'd0;
            tbl_rsp_data  <= 8'd0;
            tbl_rsp_valid <= 1'b0;
            adc_data_cap  <= 16'd0;
            tbl_data_cap  <= 8'd0;
        end else begin
            // Pulse outputs default low unless explicitly asserted below.
            eng_start     <= 1'b0;
            adc_valid     <= 1'b0;
            tbl_rsp_valid <= 1'b0;

            case (state)
            //--------------------------------------------------------------
            S_IDLE: begin
                // Keep both chip selects released while arbitrating.
                adc_cs_n   <= 1'b1;
                calib_cs_n <= 1'b1;

                // ADC slot boundary has absolute priority and is punctual.
                if (slot_cnt == 10'd0) begin
                    state     <= S_ADC_SETUP;
                    adc_cs_n  <= 1'b0;
                    dly       <= CS_SETUP[7:0];
                end
                // Table request, only if the full frame fits before the next
                // ADC slot (otherwise stay idle and let the ADC go first).
                else if (tbl_pending_r &&
                         (slot_cnt <= TBL_FIT_PHASE[9:0])) begin
                    state      <= S_TBL_SETUP;
                    calib_cs_n <= 1'b0;
                    dly        <= CS_SETUP[7:0];
                    eng_nbits  <= 6'd24;
                    // 0x03 read command, latched address, dummy third byte.
                    eng_tx     <= {8'h03, accept_addr, 8'h00};
                end
            end

            //--------------------------------------------------------------
            S_ADC_SETUP: begin
                adc_cs_n <= 1'b0;
                if (dly == 8'd0) begin
                    // 16 dummy MOSI bits; the ADC drives 16 sample bits MISO.
                    eng_nbits <= 6'd16;
                    eng_tx    <= {16'hFFFF, 8'h00};
                    eng_start <= 1'b1;
                    state     <= S_ADC_XFER;
                end else begin
                    dly <= dly - 8'd1;
                end
            end

            S_ADC_XFER: begin
                adc_cs_n <= 1'b0;
                if (eng_done) begin
                    adc_data_cap <= eng_rx[15:0]; // 16-bit sample
                    state        <= S_ADC_HOLD;
                    dly          <= CS_HOLD[7:0];
                end
            end

            S_ADC_HOLD: begin
                adc_cs_n <= 1'b0;
                if (dly == 8'd0) begin
                    adc_cs_n   <= 1'b1;          // release ADC CS
                    adc_sample  <= adc_data_cap;
                    adc_valid  <= 1'b1;          // new sample available
                    state      <= S_IDLE;
                end else begin
                    dly <= dly - 8'd1;
                end
            end

            //--------------------------------------------------------------
            S_TBL_SETUP: begin
                calib_cs_n <= 1'b0;
                if (dly == 8'd0) begin
                    eng_start <= 1'b1;
                    state     <= S_TBL_XFER;
                end else begin
                    dly <= dly - 8'd1;
                end
            end

            S_TBL_XFER: begin
                calib_cs_n <= 1'b0;
                if (eng_done) begin
                    // 24-bit frame: received byte #3 (data) is rx_frame[7:0].
                    tbl_data_cap <= eng_rx[7:0];
                    state        <= S_TBL_HOLD;
                    dly          <= CS_HOLD[7:0];
                end
            end

            S_TBL_HOLD: begin
                calib_cs_n <= 1'b0;
                if (dly == 8'd0) begin
                    calib_cs_n   <= 1'b1;        // release table CS
                    tbl_rsp_addr <= accept_addr; // address captured at accept
                    tbl_rsp_data <= tbl_data_cap;// table value at that address
                    tbl_rsp_valid<= 1'b1;        // receipt available
                    state        <= S_IDLE;
                end else begin
                    dly <= dly - 8'd1;
                end
            end

            //--------------------------------------------------------------
            default: state <= S_IDLE;
            endcase
        end
    end

endmodule
