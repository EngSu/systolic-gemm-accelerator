////////////////////////////////////////////////////////////////////////////////
// Author:        Sumaia A
// Project:       systolic-gemm-accelerator
// Module:        result_streamer
// Target:        Zynq-7000 XC7Z020 (ZedBoard), Vivado 2025.2
// Description:   Sends NUM_WORDS 32-bit results as one AXI4-Stream packet,
//                word 0 first, tlast on the last word. One word per clock
//                when the sink is ready. Built for the AXI DMA S2MM channel,
//                which replaces 16 CPU reads of the RESULT registers.
// Notes:         start is a one-clock pulse, ignored while busy.
//                data_flat must stay stable from start until busy falls; the
//                top guarantees this by refusing START while busy.
//                Output registers: tvalid never waits for tready, and tdata
//                and tlast hold while tvalid is high and tready is low
//                (AXI4-Stream rule, ARM IHI 0051).
//                Timing: with tready held high, start on edge 0 gives
//                tvalid from edge 1 and busy low after edge NUM_WORDS.
////////////////////////////////////////////////////////////////////////////////
`timescale 1ns/1ps

module result_streamer #(
    parameter integer NUM_WORDS = 16
)(
    input  wire                      clk,
    input  wire                      rst_n,
    input  wire                      start,
    input  wire [NUM_WORDS*32-1:0]   data_flat,   // word i at [i*32 +: 32]
    output wire                      busy,
    output reg                       m_tvalid,
    input  wire                      m_tready,
    output reg  [31:0]               m_tdata,
    output reg                       m_tlast
);
    localparam integer IW = (NUM_WORDS <= 1) ? 1 : $clog2(NUM_WORDS);

    reg [IW-1:0] idx;    // index of the word on m_tdata
    wire         beat = m_tvalid && m_tready;

    assign busy = m_tvalid;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            m_tvalid <= 1'b0;
            m_tlast  <= 1'b0;
            m_tdata  <= 32'd0;
            idx      <= {IW{1'b0}};
        end else if (!m_tvalid) begin
            if (start) begin
                m_tvalid <= 1'b1;
                m_tdata  <= data_flat[0 +: 32];
                m_tlast  <= (NUM_WORDS == 1);
                idx      <= {IW{1'b0}};
            end
        end else if (beat) begin
            if (m_tlast) begin
                m_tvalid <= 1'b0;
                m_tlast  <= 1'b0;
            end else begin
                idx     <= idx + 1'b1;
                m_tdata <= data_flat[(idx + 1) * 32 +: 32];
                m_tlast <= (idx + 1 == NUM_WORDS - 1);
            end
        end
    end
endmodule
