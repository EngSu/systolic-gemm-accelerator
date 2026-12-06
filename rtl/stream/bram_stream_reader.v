////////////////////////////////////////////////////////////////////////////////
// Author:        Sumaia A
// Project:       systolic-gemm-accelerator
// Module:        bram_stream_reader
// Target:        Zynq-7000 XC7Z020 (ZedBoard), Vivado 2025.2
// Description:   Reads NUM_WORDS 32-bit words from a block RAM port, starting
//                at word 0, and sends them as an AXI4-Stream (tlast on the
//                final word). Used by the BRAM variant: the ARM writes the
//                packed operands through an AXI BRAM Controller on the other
//                RAM port, then STREAM_ARM starts this reader.
// Notes:         BRAM port uses byte addresses (word index << 2) like the AXI
//                BRAM Controller / Block Memory Generator. READ_LATENCY is the
//                RAM's read latency in clocks (1 for a BMG without output
//                registers). Reads are issued only when the output FIFO has
//                room for every read in flight, so back-pressure on m_axis
//                never loses data. tvalid never waits for tready (AXI4-Stream
//                compliant). A start while busy is ignored.
////////////////////////////////////////////////////////////////////////////////
`timescale 1ns/1ps

module bram_stream_reader #(
    parameter integer NUM_WORDS    = 16,
    parameter integer READ_LATENCY = 1,
    parameter integer FIFO_DEPTH   = 4,    // must be >= READ_LATENCY + 1
    parameter integer ADDR_WIDTH   = 32
)(
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 clk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF m_axis, ASSOCIATED_RESET rst_n" *)
    input  wire                  clk,
    (* X_INTERFACE_INFO = "xilinx.com:signal:reset:1.0 rst_n RST" *)
    (* X_INTERFACE_PARAMETER = "POLARITY ACTIVE_LOW" *)
    input  wire                  rst_n,
    input  wire                  start,        // one-cycle pulse
    output wire                  busy,

    // Block RAM port (read only)
    (* X_INTERFACE_INFO = "xilinx.com:interface:bram:1.0 BRAM_PORT ADDR" *)
    (* X_INTERFACE_MODE = "master" *)
    output wire [ADDR_WIDTH-1:0] bram_addr,
    (* X_INTERFACE_INFO = "xilinx.com:interface:bram:1.0 BRAM_PORT CLK" *)
    output wire                  bram_clk,
    (* X_INTERFACE_INFO = "xilinx.com:interface:bram:1.0 BRAM_PORT DIN" *)
    output wire [31:0]           bram_din,
    (* X_INTERFACE_INFO = "xilinx.com:interface:bram:1.0 BRAM_PORT DOUT" *)
    input  wire [31:0]           bram_dout,
    (* X_INTERFACE_INFO = "xilinx.com:interface:bram:1.0 BRAM_PORT EN" *)
    output wire                  bram_en,
    (* X_INTERFACE_INFO = "xilinx.com:interface:bram:1.0 BRAM_PORT RST" *)
    output wire                  bram_rst,
    (* X_INTERFACE_INFO = "xilinx.com:interface:bram:1.0 BRAM_PORT WE" *)
    output wire [3:0]            bram_we,

    // AXI4-Stream master
    output wire [31:0]           m_axis_tdata,
    output wire                  m_axis_tvalid,
    input  wire                  m_axis_tready,
    output wire                  m_axis_tlast
);
    localparam integer CW = $clog2(NUM_WORDS + 1);
    localparam integer FW = $clog2(FIFO_DEPTH + 1);
    localparam integer PW = (FIFO_DEPTH <= 1) ? 1 : $clog2(FIFO_DEPTH);

    reg          active;
    reg [CW-1:0] issued;     // reads issued
    reg [CW-1:0] sent;       // words accepted downstream

    // Read pipeline: valid and last flags travel with each read.
    reg [READ_LATENCY-1:0] pipe_v, pipe_l;
    integer inflight_n, i;
    always @* begin
        inflight_n = 0;
        for (i = 0; i < READ_LATENCY; i = i + 1) inflight_n = inflight_n + pipe_v[i];
    end

    // Output FIFO
    reg [32:0]   fifo [0:FIFO_DEPTH-1];   // {last, data}
    reg [PW-1:0] wr_ptr, rd_ptr;
    reg [FW-1:0] count;

    wire pop   = m_axis_tvalid && m_axis_tready;
    wire push  = pipe_v[READ_LATENCY-1];
    wire issue = active && (issued < NUM_WORDS) &&
                 ((count + inflight_n) < FIFO_DEPTH);

    assign busy          = active;
    assign bram_clk      = clk;
    assign bram_rst      = ~rst_n;
    assign bram_we       = 4'b0000;
    assign bram_din      = 32'd0;
    assign bram_en       = issue;
    assign bram_addr     = {{(ADDR_WIDTH-CW-2){1'b0}}, issued, 2'b00};
    assign m_axis_tvalid = (count != 0);
    assign m_axis_tdata  = fifo[rd_ptr][31:0];
    assign m_axis_tlast  = fifo[rd_ptr][32];

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            active <= 1'b0;  issued <= 0;  sent <= 0;
            pipe_v <= 0;  pipe_l <= 0;
            wr_ptr <= 0;  rd_ptr <= 0;  count <= 0;
        end else begin
            if (start && !active) begin
                active <= 1'b1;  issued <= 0;  sent <= 0;
            end

            // Shift the read pipeline; stage 0 is this cycle's read.
            pipe_v <= {pipe_v, issue};
            pipe_l <= {pipe_l, (issue && (issued == NUM_WORDS - 1))};
            if (issue) issued <= issued + 1'b1;

            if (push) begin
                fifo[wr_ptr] <= {pipe_l[READ_LATENCY-1], bram_dout};
                wr_ptr <= (wr_ptr == FIFO_DEPTH - 1) ? 0 : wr_ptr + 1'b1;
            end
            if (pop) begin
                rd_ptr <= (rd_ptr == FIFO_DEPTH - 1) ? 0 : rd_ptr + 1'b1;
                sent   <= sent + 1'b1;
                if (sent == NUM_WORDS - 1) active <= 1'b0;
            end
            count <= count + push - pop;
        end
    end
endmodule
