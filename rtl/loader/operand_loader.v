////////////////////////////////////////////////////////////////////////////////
// Author:        Sumaia A
// Project:       systolic-gemm-accelerator
// Module:        operand_loader
// Target:        Zynq-7000 XC7Z020 (ZedBoard), Vivado 2025.2
// Description:   Turns a stream of packed 32-bit words into bank write beats
//                for os_gemm_banked_top. One module shared by every transfer
//                path (AXI4-Lite push, BRAM reader, AXI DMA over ACP).
// Notes:         Word format, for each k = 0..K-1 in order: the ROWS values of
//                A column k (A[0][k]..A[ROWS-1][k]), then the COLS values of
//                B row k (B[k][0]..B[k][COLS-1]). Two int16 values per word,
//                the earlier value in bits [15:0]. If ROWS+COLS is odd, the
//                upper half of the last word of each k is padding (ignored).
//                Total words = K * ceil((ROWS+COLS)/2).
////////////////////////////////////////////////////////////////////////////////

`timescale 1ns/1ps

module operand_loader #(
    parameter integer DATA_WIDTH = 16,
    parameter integer ROWS = 4,
    parameter integer COLS = 4,
    parameter integer K = 4,
    parameter integer ADDR_WIDTH = (K <= 1) ? 1 : $clog2(K)
)(
    input  wire                        clk,
    input  wire                        rst_n,

    // Control
    input  wire                        arm,          // pulse: begin a new load
    output wire                        busy,         // a load is in progress
    output reg                         done,         // one-cycle pulse: all K beats written
    output reg                         err_len,      // sticky until next arm: tlast misplaced

    // Packed operand stream (AXI4-Stream subset)
    input  wire                        s_tvalid,
    output wire                        s_tready,
    input  wire [31:0]                 s_tdata,
    input  wire                        s_tlast,

    // To os_gemm_banked_top
    input  wire                        core_load_ready,
    output wire                        load_begin,
    output reg                         a_wr_en,
    output reg                         b_wr_en,
    output reg  [ADDR_WIDTH-1:0]       wr_addr,
    output reg  [ROWS*DATA_WIDTH-1:0]  a_wr_data_flat,
    output reg  [COLS*DATA_WIDTH-1:0]  b_wr_data_flat
);
    localparam integer VALS       = ROWS + COLS;          // values per k
    localparam integer WORDS_PER_K = (VALS + 1) / 2;
    localparam integer SLOTS      = 2 * WORDS_PER_K;      // value slots per k
    localparam integer TOTAL_WORDS = K * WORDS_PER_K;
    localparam integer WCNT_W     = (WORDS_PER_K <= 1) ? 1 : $clog2(WORDS_PER_K);
    localparam integer TCNT_W     = (TOTAL_WORDS <= 1) ? 1 : $clog2(TOTAL_WORDS);

    localparam [1:0] IDLE = 2'd0, BEGIN = 2'd1, RECV = 2'd2, FLUSH = 2'd3;
    reg [1:0] state;

    reg [WCNT_W-1:0]            word_in_k;     // word index inside the current k group
    reg [ADDR_WIDTH-1:0]        k_idx;         // k group being assembled
    reg [TCNT_W-1:0]            word_total;    // words accepted so far
    reg [SLOTS*DATA_WIDTH-1:0]  asm_buf;       // assembly buffer for one k group

    assign busy       = (state != IDLE);
    assign load_begin = (state == BEGIN);
    assign s_tready   = (state == RECV);

    wire accept      = s_tvalid && s_tready;
    wire last_of_k   = (word_in_k == WORDS_PER_K - 1);
    wire last_of_all = (word_total == TOTAL_WORDS - 1);

    // Buffer contents including the word being accepted this cycle.
    reg [SLOTS*DATA_WIDTH-1:0] next_buf;
    always @* begin
        next_buf = asm_buf;
        next_buf[word_in_k*2*DATA_WIDTH +: 2*DATA_WIDTH] = s_tdata[2*DATA_WIDTH-1:0];
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state          <= IDLE;
            word_in_k      <= {WCNT_W{1'b0}};
            k_idx          <= {ADDR_WIDTH{1'b0}};
            word_total     <= {TCNT_W{1'b0}};
            asm_buf        <= {SLOTS*DATA_WIDTH{1'b0}};
            done           <= 1'b0;
            err_len        <= 1'b0;
            a_wr_en        <= 1'b0;
            b_wr_en        <= 1'b0;
            wr_addr        <= {ADDR_WIDTH{1'b0}};
            a_wr_data_flat <= {ROWS*DATA_WIDTH{1'b0}};
            b_wr_data_flat <= {COLS*DATA_WIDTH{1'b0}};
        end else begin
            done    <= 1'b0;
            a_wr_en <= 1'b0;
            b_wr_en <= 1'b0;

            case (state)
                IDLE: begin
                    // Only arm when the core can accept a load (not computing).
                    if (arm && core_load_ready) begin
                        state      <= BEGIN;
                        err_len    <= 1'b0;
                        word_in_k  <= {WCNT_W{1'b0}};
                        k_idx      <= {ADDR_WIDTH{1'b0}};
                        word_total <= {TCNT_W{1'b0}};
                    end
                end

                // One cycle of load_begin clears the core's loaded flags.
                // No bank write may coincide with it.
                BEGIN: state <= RECV;

                RECV: begin
                    if (accept) begin
                        asm_buf    <= next_buf;
                        word_total <= word_total + 1'b1;
                        // tlast must be high on the final word and only there.
                        if (s_tlast != last_of_all)
                            err_len <= 1'b1;

                        if (last_of_k) begin
                            // Registered write beat: same k address in every bank.
                            a_wr_en        <= 1'b1;
                            b_wr_en        <= 1'b1;
                            wr_addr        <= k_idx;
                            a_wr_data_flat <= next_buf[0 +: ROWS*DATA_WIDTH];
                            b_wr_data_flat <= next_buf[ROWS*DATA_WIDTH +: COLS*DATA_WIDTH];
                            word_in_k      <= {WCNT_W{1'b0}};
                            k_idx          <= k_idx + 1'b1;
                        end else begin
                            word_in_k <= word_in_k + 1'b1;
                        end

                        if (last_of_all)
                            state <= FLUSH;
                    end
                end

                // The final write beat is on the bus this cycle; report done
                // one cycle later so the core's loaded flags are all set.
                FLUSH: begin
                    done  <= 1'b1;
                    state <= IDLE;
                end

                default: state <= IDLE;
            endcase
        end
    end
endmodule
