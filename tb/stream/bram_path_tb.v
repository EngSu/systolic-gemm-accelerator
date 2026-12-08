////////////////////////////////////////////////////////////////////////////////
// Author:        Sumaia A
// Project:       systolic-gemm-accelerator
// Testbench:     bram_path_tb
// Description:   End-to-end BRAM variant: the testbench writes packed operands
//                into a block-RAM model (as the ARM does through the AXI BRAM
//                Controller), selects SRC_SEL = 2, issues STREAM_ARM, and
//                bram_stream_reader streams the words from the RAM into
//                gemm_accel_axi_top. Checks every C element against a 32-bit
//                wrapping reference, CYCLES, LOAD_CYCLES, LOADER_ERR, and that
//                the reader is idle after every load. Case 0 = all -32768.
// Parameters:    ROWS, COLS, K, READ_LATENCY, NCASES, SEED.
////////////////////////////////////////////////////////////////////////////////
`timescale 1ns/1ps
module bram_path_tb;
    parameter integer ROWS = 4, COLS = 4, K = 4, READ_LATENCY = 1, NCASES = 10, SEED = 20261206;
    localparam integer WPK = (ROWS + COLS + 1) / 2;
    localparam integer TOTAL = K * WPK;
    localparam [11:0] COMMAND = 12'h000, STATUS = 12'h004, SRC_SEL = 12'h010,
                      CYCLES = 12'h018, LOAD_CYCLES = 12'h01c, RESULT = 12'h200;
    localparam [1:0] OKAY = 2'b00, SLVERR = 2'b10;

    reg clk = 0;  always #5 clk = ~clk;
    reg rst_n = 0;
    reg  [11:0] awaddr = 0, araddr = 0;
    reg         awvalid = 0, wvalid = 0, arvalid = 0;
    reg  [31:0] wdata = 0;
    reg  [3:0]  wstrb = 4'hf;
    wire        awready, wready, bvalid, arready, rvalid;
    wire [1:0]  bresp, rresp;
    wire [31:0] rdata;

    wire        stream_start, rd_busy, bram_en, bram_clk, bram_rst;
    wire [31:0] bram_addr, bram_din, axis_tdata;
    wire [3:0]  bram_we;
    wire        axis_tvalid, axis_tready, axis_tlast;
    reg  [31:0] mem [0:TOTAL-1];
    reg  [31:0] dpipe [0:READ_LATENCY-1];

    gemm_accel_axi_top #(.ROWS(ROWS), .COLS(COLS), .K(K)) dut (
        .s_axi_aclk(clk), .s_axi_aresetn(rst_n),
        .s_axi_awaddr(awaddr), .s_axi_awprot(3'd0), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(wstrb), .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(1'b1),
        .s_axi_araddr(araddr), .s_axi_arprot(3'd0), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(rdata), .s_axi_rresp(rresp), .s_axi_rvalid(rvalid), .s_axi_rready(1'b1),
        .s_axis_tdata(axis_tdata), .s_axis_tvalid(axis_tvalid), .s_axis_tready(axis_tready),
        .s_axis_tlast(axis_tlast), .stream_start_o(stream_start),
        .m_axis_tdata(), .m_axis_tvalid(), .m_axis_tready(1'b0), .m_axis_tlast());

    bram_stream_reader #(.NUM_WORDS(TOTAL), .READ_LATENCY(READ_LATENCY),
                         .FIFO_DEPTH(READ_LATENCY + 3)) reader (
        .clk(clk), .rst_n(rst_n), .start(stream_start), .busy(rd_busy),
        .bram_addr(bram_addr), .bram_clk(bram_clk), .bram_din(bram_din), .bram_dout(dpipe[READ_LATENCY-1]),
        .bram_en(bram_en), .bram_rst(bram_rst), .bram_we(bram_we),
        .m_axis_tdata(axis_tdata), .m_axis_tvalid(axis_tvalid), .m_axis_tready(axis_tready),
        .m_axis_tlast(axis_tlast));

    always @(posedge clk) begin : ram
        integer s;
        for (s = READ_LATENCY - 1; s > 0; s = s - 1) dpipe[s] <= dpipe[s-1];
        dpipe[0] <= bram_en ? mem[bram_addr[31:2]] : 32'hDEAD_BEEF;
    end

    integer errors = 0, checks = 0, seed;
    // ---------- AXI4-Lite master (ready/valid only change on clock edges) ----------
    task axi_write(input [11:0] a, input [31:0] d, output [1:0] resp);
        reg aw_hs, w_hs;
        begin
            @(negedge clk);
            awaddr = a;  wdata = d;  awvalid = 1;  wvalid = 1;
            while (awvalid || wvalid) begin
                aw_hs = awvalid && awready;  w_hs = wvalid && wready;
                @(negedge clk);
                if (aw_hs) awvalid = 0;
                if (w_hs)  wvalid  = 0;
            end
            while (!bvalid) @(negedge clk);
            resp = bresp;
            @(negedge clk);
        end
    endtask

    task axi_read(input [11:0] a, output [31:0] d, output [1:0] resp);
        reg ar_hs;
        begin
            @(negedge clk);
            araddr = a;  arvalid = 1;
            while (arvalid) begin
                ar_hs = arvalid && arready;
                @(negedge clk);
                if (ar_hs) arvalid = 0;
            end
            while (!rvalid) @(negedge clk);
            d = rdata;  resp = rresp;
            @(negedge clk);
        end
    endtask

    task expect_write(input [11:0] a, input [31:0] d, input [1:0] want, input [8*40-1:0] what);
        reg [1:0] r;
        begin
            axi_write(a, d, r);
            checks = checks + 1;
            if (r !== want) begin
                errors = errors + 1;
                $display("FAIL: %0s: write 0x%03h=%0d got resp %b, expected %b", what, a, d, r, want);
            end
        end
    endtask



    reg signed [15:0] A [0:ROWS-1][0:K-1];
    reg signed [15:0] B [0:K-1][0:COLS-1];
    reg signed [31:0] C_ref [0:ROWS-1][0:COLS-1];

    // Write A and B into the RAM in the loader's packed format.
    task make_case(input integer mode);
        integer r, c, k, v;
        begin
            for (r = 0; r < ROWS; r = r + 1) for (k = 0; k < K; k = k + 1) begin
                v = $random(seed);  A[r][k] = (mode == 2) ? 16'sh8000 : v[15:0]; end
            for (k = 0; k < K; k = k + 1) for (c = 0; c < COLS; c = c + 1) begin
                v = $random(seed);  B[k][c] = (mode == 2) ? 16'sh8000 : v[15:0]; end
            for (r = 0; r < ROWS; r = r + 1) for (c = 0; c < COLS; c = c + 1) begin
                C_ref[r][c] = 0;
                for (k = 0; k < K; k = k + 1) C_ref[r][c] = C_ref[r][c] + A[r][k] * B[k][c];
            end
            for (k = 0; k < TOTAL; k = k + 1) mem[k] = 0;
            for (k = 0; k < K; k = k + 1)
                for (v = 0; v < ROWS + COLS; v = v + 1)
                    if (v % 2 == 0) mem[k*WPK + v/2][15:0]  = (v < ROWS) ? A[v][k] : B[k][v-ROWS];
                    else            mem[k*WPK + v/2][31:16] = (v < ROWS) ? A[v][k] : B[k][v-ROWS];
        end
    endtask

    reg [31:0] d;  reg [1:0] r;
    integer n, rr, cc, polls, lcyc_first;

    initial begin
        seed = SEED;
        repeat (4) @(posedge clk);  @(negedge clk) rst_n = 1;
        $display("bram_path_tb ROWS=%0d COLS=%0d K=%0d L=%0d words=%0d", ROWS, COLS, K, READ_LATENCY, TOTAL);
        expect_write(SRC_SEL, 2, OKAY, "SRC_SEL=2");
        for (n = 0; n < NCASES; n = n + 1) begin
            make_case(n == 0 ? 2 : 0);
            expect_write(COMMAND, 8, OKAY, "STREAM_ARM");
            polls = 0;  d = 32'h40;
            while ((d[6] || rd_busy) && polls < 200 + TOTAL) begin axi_read(STATUS, d, r); polls = polls + 1; end
            checks = checks + 1;
            if (!d[1] || d[6] || d[7] || rd_busy) begin
                errors = errors + 1;
                $display("FAIL case %0d: STATUS 0x%02h reader busy %b after load", n, d[7:0], rd_busy);
            end
            axi_read(LOAD_CYCLES, d, r);
            if (n == 0) begin
                lcyc_first = d;
                $display("LOAD_CYCLES = %0d (gap-free loader minimum is %0d)", d, TOTAL + 4);
            end
            checks = checks + 1;
            if (d !== lcyc_first) begin errors = errors + 1; $display("FAIL case %0d: LOAD_CYCLES %0d varies", n, d); end
            expect_write(COMMAND, 1, OKAY, "START");
            polls = 0;  d = 0;
            while (!d[3] && polls < 1000) begin axi_read(STATUS, d, r); polls = polls + 1; end
            for (rr = 0; rr < ROWS; rr = rr + 1)
                for (cc = 0; cc < COLS; cc = cc + 1) begin
                    axi_read(RESULT + 4*(rr*COLS + cc), d, r);
                    checks = checks + 1;
                    if (r !== OKAY || $signed(d) !== C_ref[rr][cc]) begin
                        errors = errors + 1;
                        $display("FAIL case %0d C[%0d][%0d] got %0d expected %0d", n, rr, cc, $signed(d), C_ref[rr][cc]);
                    end
                end
            axi_read(CYCLES, d, r);  checks = checks + 1;
            if (d !== K + ROWS + COLS + 1) begin errors = errors + 1; $display("FAIL case %0d: CYCLES=%0d", n, d); end
        end
        if (errors == 0) $display("ALL BRAM PATH TESTS PASSED (%0d checks)", checks);
        else             $display("BRAM PATH TESTS FAILED: %0d errors", errors);
        $finish;
    end
    initial begin #20000000; $display("FAIL: global timeout"); $finish; end
endmodule
