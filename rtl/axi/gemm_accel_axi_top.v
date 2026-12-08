////////////////////////////////////////////////////////////////////////////////
// Author:        Sumaia A
// Project:       systolic-gemm-accelerator
// Module:        gemm_accel_axi_top
// Target:        Zynq-7000 XC7Z020 (ZedBoard), Vivado 2025.2
// Description:   Unified accelerator top: one compute datapath
//                (os_gemm_banked_top) with three ways to load operands:
//                  SRC_SEL 0  legacy staging registers (as os_gemm_axi_lite_top)
//                  SRC_SEL 1  GP push: packed words written to LOAD_DATA
//                  SRC_SEL 2  AXI4-Stream slave s_axis (BRAM reader or AXI DMA)
//                Paths 1 and 2 go through operand_loader. Adds hardware cycle
//                counters for compute (CYCLES) and loading (LOAD_CYCLES).
//                Results leave by the RESULT registers or, on command, as one
//                AXI4-Stream packet on m_axis (result_streamer), for a DMA.
// Notes:         Register map (byte offsets), unchanged entries as before:
//                  0x000 COMMAND  W  1 START, 2 LOAD_BEGIN, 4 COMMIT, 8 STREAM_ARM,
//                                    16 RESULT_STREAM
//                  0x004 STATUS   R  b0 LOAD_READY b1 START_READY b2 BUSY
//                                    b3 DONE_STICKY b4 DONE_PULSE b5 STAGED_ALL
//                                    b6 LOADER_BUSY b7 LOADER_ERR b8 RESULT_BUSY
//                  0x008 LOAD_INDEX R/W   0x00C CONFIG R {K,COLS,ROWS}
//                  0x010 SRC_SEL  R/W  0, 1 or 2; write only when idle
//                  0x014 LOAD_DATA W   SRC_SEL=1 and loader armed; the write
//                                    response is held until the loader takes
//                                    the word; tlast is generated here
//                  0x018 CYCLES   R  clocks from the START pulse to DONE
//                  0x01C LOAD_CYCLES R  clocks from STREAM_ARM to loader done
//                  0x100 A_STAGE, 0x140 B_STAGE, 0x200 RESULT  (unchanged)
//                RESULT_STREAM sends C[0][0], C[0][1], ... C[ROWS-1][COLS-1]
//                (RESULT register order) on m_axis, tlast on the last word.
//                It is accepted only when results are valid (DONE_STICKY, not
//                busy) and no packet is in flight; START is refused while a
//                packet is in flight, so the results cannot change under it.
//                LOAD_BEGIN and STREAM_ARM clear DONE_STICKY, so issue
//                RESULT_STREAM before arming the next load.
//                Legacy LOAD_BEGIN, COMMIT, LOAD_INDEX and stage writes are
//                accepted only when SRC_SEL = 0. START is refused while the
//                loader or the result streamer is busy. Illegal accesses
//                return SLVERR.
//                Two guards are defensive: the LOAD_DATA word limit and the
//                !ld_busy term on START. With one outstanding AXI4-Lite
//                transaction neither condition can be reached (the loader is
//                idle again, and start_ready is low, before the next write
//                can execute); mutation tests confirm they are not observable.
//                Packed word format: see rtl/loader/operand_loader.v.
//                Supported: 1 <= ROWS, COLS <= 16 and 1 <= K <= 255.
////////////////////////////////////////////////////////////////////////////////
`timescale 1ns/1ps

module gemm_accel_axi_top #(
    parameter integer ROWS = 4,
    parameter integer COLS = 4,
    parameter integer K = 4,
    parameter integer AXI_ADDR_WIDTH = 12
)(
    (* X_INTERFACE_INFO = "xilinx.com:signal:clock:1.0 s_axi_aclk CLK" *)
    (* X_INTERFACE_PARAMETER = "ASSOCIATED_BUSIF s_axi:s_axis:m_axis, ASSOCIATED_RESET s_axi_aresetn" *)
    input  wire                         s_axi_aclk,
    input  wire                         s_axi_aresetn,
    // AXI4-Lite slave
    input  wire [AXI_ADDR_WIDTH-1:0]    s_axi_awaddr,
    input  wire [2:0]                   s_axi_awprot,
    input  wire                         s_axi_awvalid,
    output wire                         s_axi_awready,
    input  wire [31:0]                  s_axi_wdata,
    input  wire [3:0]                   s_axi_wstrb,
    input  wire                         s_axi_wvalid,
    output wire                         s_axi_wready,
    output reg  [1:0]                   s_axi_bresp,
    output reg                          s_axi_bvalid,
    input  wire                         s_axi_bready,
    input  wire [AXI_ADDR_WIDTH-1:0]    s_axi_araddr,
    input  wire [2:0]                   s_axi_arprot,
    input  wire                         s_axi_arvalid,
    output wire                         s_axi_arready,
    output reg  [31:0]                  s_axi_rdata,
    output reg  [1:0]                   s_axi_rresp,
    output reg                          s_axi_rvalid,
    input  wire                         s_axi_rready,
    // AXI4-Stream slave (packed operand words)
    input  wire [31:0]                  s_axis_tdata,
    input  wire                         s_axis_tvalid,
    output wire                         s_axis_tready,
    input  wire                         s_axis_tlast,
    // One-cycle pulse when STREAM_ARM is accepted with SRC_SEL = 2. Tells an
    // external stream source (bram_stream_reader) to start sending; this keeps
    // the s_axis link AXI4-Stream compliant (the source never waits for TREADY
    // before asserting TVALID).
    output wire                         stream_start_o,
    // AXI4-Stream master (results, one packet of ROWS*COLS 32-bit words)
    output wire [31:0]                  m_axis_tdata,
    output wire                         m_axis_tvalid,
    input  wire                         m_axis_tready,
    output wire                         m_axis_tlast
);
    // Derived width is a localparam, not a parameter: a Vivado module
    // reference evaluates parameter defaults once (at K = 4) and keeps them
    // when only K is changed, which left a K = 64 build with 2-bit indexes.
    localparam integer ADDR_WIDTH = (K <= 1) ? 1 : $clog2(K);
    localparam [1:0] RESP_OKAY = 2'b00, RESP_SLVERR = 2'b10;
    localparam integer COMMAND_ADDR     = 'h000;
    localparam integer STATUS_ADDR      = 'h004;
    localparam integer LOAD_INDEX_ADDR  = 'h008;
    localparam integer CONFIG_ADDR      = 'h00c;
    localparam integer SRC_SEL_ADDR     = 'h010;
    localparam integer LOAD_DATA_ADDR   = 'h014;
    localparam integer CYCLES_ADDR      = 'h018;
    localparam integer LOAD_CYCLES_ADDR = 'h01c;
    localparam integer A_STAGE_BASE     = 'h100;
    localparam integer B_STAGE_BASE     = 'h140;
    localparam integer C_RESULT_BASE    = 'h200;

    localparam [1:0] SRC_LEGACY = 2'd0, SRC_GP = 2'd1, SRC_STREAM = 2'd2;
    localparam integer TOTAL_WORDS = K * ((ROWS + COLS + 1) / 2);

    // ---------------- legacy staging state ----------------
    reg [ROWS*16-1:0]    a_stage;
    reg [COLS*16-1:0]    b_stage;
    reg [ROWS-1:0]       a_stage_written;
    reg [COLS-1:0]       b_stage_written;
    reg [ADDR_WIDTH-1:0] load_index;
    reg                  done_sticky;
    reg                  accel_start, accel_load_begin, accel_commit;

    // ---------------- new state ----------------
    reg  [1:0]  src_sel;
    reg         stream_arm;          // one-cycle pulse to the loader
    reg         gp_pending;          // a LOAD_DATA word waits for the loader
    reg  [31:0] gp_data;
    reg  [15:0] gp_word_count;       // words accepted on the GP path
    reg  [31:0] cycles, load_cycles;
    reg         cyc_run, load_cyc_run;
    reg         res_start;           // one-cycle pulse to the result streamer
    wire        res_busy;

    // ---------------- loader ----------------
    wire                  ld_busy, ld_done, ld_err;
    wire                  ld_tready;
    wire                  ld_load_begin, ld_a_wr_en, ld_b_wr_en;
    wire [ADDR_WIDTH-1:0] ld_wr_addr;
    wire [ROWS*16-1:0]    ld_a_data;
    wire [COLS*16-1:0]    ld_b_data;
    wire                  load_ready, start_ready, busy, done;
    wire [ROWS*COLS*32-1:0] c_flat;

    wire        gp_tlast  = (gp_word_count == TOTAL_WORDS - 1);
    wire        ld_tvalid = (src_sel == SRC_GP) ? gp_pending :
                            (src_sel == SRC_STREAM) ? s_axis_tvalid : 1'b0;
    wire [31:0] ld_tdata  = (src_sel == SRC_GP) ? gp_data : s_axis_tdata;
    wire        ld_tlast  = (src_sel == SRC_GP) ? gp_tlast : s_axis_tlast;
    assign s_axis_tready  = (src_sel == SRC_STREAM) && ld_tready;
    assign stream_start_o = stream_arm && (src_sel == SRC_STREAM);
    wire        gp_accept = (src_sel == SRC_GP) && gp_pending && ld_tready;

    operand_loader #(.DATA_WIDTH(16), .ROWS(ROWS), .COLS(COLS), .K(K)) u_loader (
        .clk(s_axi_aclk), .rst_n(s_axi_aresetn),
        .arm(stream_arm), .busy(ld_busy), .done(ld_done), .err_len(ld_err),
        .s_tvalid(ld_tvalid), .s_tready(ld_tready), .s_tdata(ld_tdata), .s_tlast(ld_tlast),
        .core_load_ready(load_ready), .load_begin(ld_load_begin),
        .a_wr_en(ld_a_wr_en), .b_wr_en(ld_b_wr_en), .wr_addr(ld_wr_addr),
        .a_wr_data_flat(ld_a_data), .b_wr_data_flat(ld_b_data)
    );

    // ---------------- compute core: one write port, two sources ----------------
    os_gemm_banked_top #(.DATA_WIDTH(16), .ACC_WIDTH(32),
        .ROWS(ROWS), .COLS(COLS), .K(K)) u_accel (
        .clk(s_axi_aclk), .rst_n(s_axi_aresetn),
        .start(accel_start),
        .load_begin(accel_load_begin | ld_load_begin),
        .a_wr_en(accel_commit | ld_a_wr_en), .b_wr_en(accel_commit | ld_b_wr_en),
        .wr_addr(ld_busy ? ld_wr_addr : load_index),
        .a_wr_data_flat(ld_busy ? ld_a_data : a_stage),
        .b_wr_data_flat(ld_busy ? ld_b_data : b_stage),
        .load_ready(load_ready), .start_ready(start_ready),
        .busy(busy), .done(done), .c_flat(c_flat)
    );

    // ---------------- result stream ----------------
    result_streamer #(.NUM_WORDS(ROWS * COLS)) u_results (
        .clk(s_axi_aclk), .rst_n(s_axi_aresetn),
        .start(res_start), .data_flat(c_flat), .busy(res_busy),
        .m_tvalid(m_axis_tvalid), .m_tready(m_axis_tready),
        .m_tdata(m_axis_tdata), .m_tlast(m_axis_tlast)
    );

    // ---------------- AXI4-Lite write path ----------------
    reg [AXI_ADDR_WIDTH-1:0] awaddr_q;
    reg [31:0] wdata_q;
    reg [3:0]  wstrb_q;
    reg aw_captured, w_captured;
    assign s_axi_awready = !aw_captured && !s_axi_bvalid;
    assign s_axi_wready  = !w_captured  && !s_axi_bvalid;
    wire execute_write = aw_captured && w_captured && !s_axi_bvalid && !gp_pending;
    wire legacy = (src_sel == SRC_LEGACY);

    reg write_allowed;
    integer wi;
    always @* begin
        write_allowed = 1'b0;
        if ((awaddr_q[1:0] == 2'b00) && (wstrb_q == 4'hf)) begin
            if (awaddr_q == COMMAND_ADDR) begin
                case (wdata_q)
                    32'd0: write_allowed = 1'b1;                                   // no-op
                    32'd1: write_allowed = start_ready && !ld_busy && !res_busy;   // START
                    32'd2: write_allowed = legacy && load_ready;                   // LOAD_BEGIN
                    32'd4: write_allowed = legacy && load_ready &&
                               (&a_stage_written) && (&b_stage_written) && (load_index < K); // COMMIT
                    32'd8: write_allowed = !legacy && load_ready && !ld_busy;      // STREAM_ARM
                    32'd16: write_allowed = (done_sticky || done) && !busy && !res_busy; // RESULT_STREAM
                    default: write_allowed = 1'b0;
                endcase
            end else if (awaddr_q == LOAD_INDEX_ADDR) begin
                write_allowed = legacy && load_ready && (wdata_q < K);
            end else if (awaddr_q == SRC_SEL_ADDR) begin
                write_allowed = (wdata_q <= 32'd2) && load_ready && !ld_busy;
            end else if (awaddr_q == LOAD_DATA_ADDR) begin
                write_allowed = (src_sel == SRC_GP) && ld_busy && (gp_word_count < TOTAL_WORDS);
            end else begin
                for (wi = 0; wi < ROWS; wi = wi + 1)
                    if (awaddr_q == (A_STAGE_BASE + 4*wi))
                        write_allowed = legacy && load_ready;
                for (wi = 0; wi < COLS; wi = wi + 1)
                    if (awaddr_q == (B_STAGE_BASE + 4*wi))
                        write_allowed = legacy && load_ready;
            end
        end
    end

    integer ri;
    always @(posedge s_axi_aclk or negedge s_axi_aresetn) begin
        if (!s_axi_aresetn) begin
            aw_captured <= 1'b0;  w_captured <= 1'b0;
            awaddr_q <= {AXI_ADDR_WIDTH{1'b0}};  wdata_q <= 32'd0;  wstrb_q <= 4'd0;
            s_axi_bresp <= RESP_OKAY;  s_axi_bvalid <= 1'b0;
            a_stage <= {ROWS*16{1'b0}};  b_stage <= {COLS*16{1'b0}};
            a_stage_written <= {ROWS{1'b0}};  b_stage_written <= {COLS{1'b0}};
            load_index <= {ADDR_WIDTH{1'b0}};
            accel_start <= 1'b0;  accel_load_begin <= 1'b0;  accel_commit <= 1'b0;
            done_sticky <= 1'b0;
            src_sel <= SRC_LEGACY;  stream_arm <= 1'b0;  res_start <= 1'b0;
            gp_pending <= 1'b0;  gp_data <= 32'd0;  gp_word_count <= 16'd0;
        end else begin
            accel_start <= 1'b0;  accel_load_begin <= 1'b0;  accel_commit <= 1'b0;
            stream_arm  <= 1'b0;
            res_start   <= 1'b0;
            if (done)
                done_sticky <= 1'b1;

            if (s_axi_awvalid && s_axi_awready) begin
                awaddr_q <= s_axi_awaddr;  aw_captured <= 1'b1;
            end
            if (s_axi_wvalid && s_axi_wready) begin
                wdata_q <= s_axi_wdata;  wstrb_q <= s_axi_wstrb;  w_captured <= 1'b1;
            end
            if (s_axi_bvalid && s_axi_bready)
                s_axi_bvalid <= 1'b0;

            // GP push completes when the loader takes the word.
            if (gp_accept) begin
                gp_pending    <= 1'b0;
                gp_word_count <= gp_word_count + 1'b1;
                aw_captured   <= 1'b0;
                w_captured    <= 1'b0;
                s_axi_bvalid  <= 1'b1;
                s_axi_bresp   <= RESP_OKAY;
            end

            if (execute_write) begin
                if (write_allowed && (awaddr_q == LOAD_DATA_ADDR)) begin
                    // Keep AW/W captured (blocks new writes) until the word is taken.
                    gp_pending <= 1'b1;
                    gp_data    <= wdata_q;
                end else begin
                    aw_captured  <= 1'b0;
                    w_captured   <= 1'b0;
                    s_axi_bvalid <= 1'b1;
                    s_axi_bresp  <= write_allowed ? RESP_OKAY : RESP_SLVERR;
                    if (write_allowed) begin
                        if (awaddr_q == COMMAND_ADDR) begin
                            if (wdata_q == 32'd1) begin
                                accel_start <= 1'b1;
                                done_sticky <= 1'b0;
                            end else if (wdata_q == 32'd2) begin
                                accel_load_begin <= 1'b1;
                                done_sticky <= 1'b0;
                                a_stage_written <= {ROWS{1'b0}};
                                b_stage_written <= {COLS{1'b0}};
                            end else if (wdata_q == 32'd4) begin
                                accel_commit <= 1'b1;
                                a_stage_written <= {ROWS{1'b0}};
                                b_stage_written <= {COLS{1'b0}};
                            end else if (wdata_q == 32'd8) begin
                                stream_arm    <= 1'b1;
                                done_sticky   <= 1'b0;
                                gp_word_count <= 16'd0;
                            end else if (wdata_q == 32'd16) begin
                                res_start <= 1'b1;
                            end
                        end else if (awaddr_q == LOAD_INDEX_ADDR) begin
                            load_index <= wdata_q[ADDR_WIDTH-1:0];
                        end else if (awaddr_q == SRC_SEL_ADDR) begin
                            src_sel <= wdata_q[1:0];
                        end else begin
                            for (ri = 0; ri < ROWS; ri = ri + 1)
                                if (awaddr_q == (A_STAGE_BASE + 4*ri)) begin
                                    a_stage[ri*16 +: 16] <= wdata_q[15:0];
                                    a_stage_written[ri] <= 1'b1;
                                end
                            for (ri = 0; ri < COLS; ri = ri + 1)
                                if (awaddr_q == (B_STAGE_BASE + 4*ri)) begin
                                    b_stage[ri*16 +: 16] <= wdata_q[15:0];
                                    b_stage_written[ri] <= 1'b1;
                                end
                        end
                    end
                end
            end
        end
    end

    // ---------------- hardware cycle counters ----------------
    // CYCLES: edges from the START pulse up to and including the DONE pulse.
    // LOAD_CYCLES: edges from the STREAM_ARM pulse up to and including loader done.
    always @(posedge s_axi_aclk or negedge s_axi_aresetn) begin
        if (!s_axi_aresetn) begin
            cycles <= 32'd0;  cyc_run <= 1'b0;
            load_cycles <= 32'd0;  load_cyc_run <= 1'b0;
        end else begin
            if (accel_start) begin
                cycles <= 32'd1;  cyc_run <= 1'b1;
            end else if (cyc_run) begin
                cycles <= cycles + 1'b1;
                if (done) cyc_run <= 1'b0;
            end
            if (stream_arm) begin
                load_cycles <= 32'd1;  load_cyc_run <= 1'b1;
            end else if (load_cyc_run) begin
                load_cycles <= load_cycles + 1'b1;
                if (ld_done) load_cyc_run <= 1'b0;
            end
        end
    end

    // ---------------- AXI4-Lite read path ----------------
    assign s_axi_arready = !s_axi_rvalid;
    reg [31:0] read_data_comb;
    reg read_allowed;
    integer rr;
    always @* begin
        read_data_comb = 32'd0;
        read_allowed = 1'b0;
        if (s_axi_araddr[1:0] == 2'b00) begin
            if (s_axi_araddr == STATUS_ADDR) begin
                read_data_comb = {23'd0, res_busy, ld_err, ld_busy,
                    ((&a_stage_written) && (&b_stage_written)),
                    done, (done_sticky || done), busy, start_ready, load_ready};
                read_allowed = 1'b1;
            end else if (s_axi_araddr == CONFIG_ADDR) begin
                read_data_comb = {8'd0, K[7:0], COLS[7:0], ROWS[7:0]};
                read_allowed = 1'b1;
            end else if (s_axi_araddr == LOAD_INDEX_ADDR) begin
                read_data_comb = load_index;
                read_allowed = 1'b1;
            end else if (s_axi_araddr == SRC_SEL_ADDR) begin
                read_data_comb = {30'd0, src_sel};
                read_allowed = 1'b1;
            end else if (s_axi_araddr == CYCLES_ADDR) begin
                read_data_comb = cycles;
                read_allowed = 1'b1;
            end else if (s_axi_araddr == LOAD_CYCLES_ADDR) begin
                read_data_comb = load_cycles;
                read_allowed = 1'b1;
            end else begin
                for (rr = 0; rr < ROWS; rr = rr + 1)
                    if (s_axi_araddr == (A_STAGE_BASE + 4*rr)) begin
                        read_data_comb = {{16{a_stage[rr*16+15]}}, a_stage[rr*16 +: 16]};
                        read_allowed = 1'b1;
                    end
                for (rr = 0; rr < COLS; rr = rr + 1)
                    if (s_axi_araddr == (B_STAGE_BASE + 4*rr)) begin
                        read_data_comb = {{16{b_stage[rr*16+15]}}, b_stage[rr*16 +: 16]};
                        read_allowed = 1'b1;
                    end
                for (rr = 0; rr < ROWS*COLS; rr = rr + 1)
                    if (s_axi_araddr == (C_RESULT_BASE + 4*rr)) begin
                        read_data_comb = c_flat[rr*32 +: 32];
                        read_allowed = (done_sticky || done) && !busy;
                    end
            end
        end
    end
    always @(posedge s_axi_aclk or negedge s_axi_aresetn) begin
        if (!s_axi_aresetn) begin
            s_axi_rdata <= 32'd0;  s_axi_rresp <= RESP_OKAY;  s_axi_rvalid <= 1'b0;
        end else begin
            if (s_axi_rvalid && s_axi_rready)
                s_axi_rvalid <= 1'b0;
            if (s_axi_arvalid && s_axi_arready) begin
                s_axi_rdata  <= read_data_comb;
                s_axi_rresp  <= read_allowed ? RESP_OKAY : RESP_SLVERR;
                s_axi_rvalid <= 1'b1;
            end
        end
    end
endmodule
