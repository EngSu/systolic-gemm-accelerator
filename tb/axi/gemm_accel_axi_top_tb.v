////////////////////////////////////////////////////////////////////////////////
// Author:        Sumaia A
// Project:       systolic-gemm-accelerator
// Testbench:     gemm_accel_axi_top_tb
// Description:   Tests the new parts of gemm_accel_axi_top through its AXI4-Lite
//                and AXI4-Stream ports, as software and a DMA would use them:
//                  1. GP push path (SRC_SEL=1, LOAD_DATA writes), NCASES random
//                     loads back to back, case 0 = all -32768 (wraps)
//                  2. Stream path (SRC_SEL=2, s_axis with random gaps)
//                  3. Switching back to the legacy path in the same run
//                  4. CYCLES = K+ROWS+COLS+1 on every run; LOAD_CYCLES =
//                     TOTAL_WORDS+4 for a gap-free stream (arm edge, BEGIN,
//                     one edge per word, FLUSH, done edge)
//                  5. SLVERR for every newly illegal access; s_axis_tready
//                     never high unless SRC_SEL=2 (checked on every edge)
//                  6. Missing s_axis_tlast sets STATUS.LOADER_ERR, which stays
//                     set until the next STREAM_ARM
//                  7. Result stream: after every run, RESULT_STREAM sends the
//                     results on m_axis (random back-pressure on most runs),
//                     checked word by word with tlast on the last; one packet
//                     per accepted command, none otherwise; STATUS.RESULT_BUSY
//                     while in flight; SLVERR for RESULT_STREAM before DONE,
//                     after STREAM_ARM or while a packet is in flight, and for
//                     START while a packet is in flight
//                Results are checked against a 32-bit wrapping reference.
// Parameters:    ROWS, COLS, K, NCASES, SEED (iverilog -P).
////////////////////////////////////////////////////////////////////////////////
`timescale 1ns/1ps

module gemm_accel_axi_top_tb;
    parameter integer ROWS = 4, COLS = 4, K = 4, NCASES = 10, SEED = 20261205;
    localparam integer WPK = (ROWS + COLS + 1) / 2;
    localparam integer TOTAL = K * WPK;

    localparam [11:0] COMMAND = 12'h000, STATUS = 12'h004, LOAD_INDEX = 12'h008,
                      CONFIG = 12'h00c, SRC_SEL = 12'h010, LOAD_DATA = 12'h014,
                      CYCLES = 12'h018, LOAD_CYCLES = 12'h01c,
                      A_STAGE = 12'h100, B_STAGE = 12'h140, RESULT = 12'h200;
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
    reg  [31:0] tdata = 0;
    reg         tvalid = 0, tlast = 0;
    wire        tready;
    wire        stream_start;
    wire [31:0] m_tdata;
    wire        m_tvalid, m_tlast;
    reg         m_tready = 1;

    gemm_accel_axi_top #(.ROWS(ROWS), .COLS(COLS), .K(K)) dut (
        .s_axi_aclk(clk), .s_axi_aresetn(rst_n),
        .s_axi_awaddr(awaddr), .s_axi_awprot(3'd0), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(wstrb), .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(1'b1),
        .s_axi_araddr(araddr), .s_axi_arprot(3'd0), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(rdata), .s_axi_rresp(rresp), .s_axi_rvalid(rvalid), .s_axi_rready(1'b1),
        .s_axis_tdata(tdata), .s_axis_tvalid(tvalid), .s_axis_tready(tready), .s_axis_tlast(tlast),
        .stream_start_o(stream_start),
        .m_axis_tdata(m_tdata), .m_axis_tvalid(m_tvalid), .m_axis_tready(m_tready), .m_axis_tlast(m_tlast)
    );

    // ---------- result stream sink ----------
    // m_bp = 1: random back-pressure; tready may be high before tvalid.
    integer m_bp = 0, m_got = 0, m_packets = 0, m_cmds = 0;
    reg [31:0] m_words [0:ROWS*COLS-1];
    reg m_hold = 0;   // tb holds m_tready low on purpose
    always @(negedge clk) if (!m_hold) m_tready <= m_bp ? ($random(seed) % 3 != 0) : 1'b1;
    always @(posedge clk) if (rst_n && m_tvalid && m_tready) begin
        if (m_got < ROWS*COLS) m_words[m_got] = m_tdata;
        if (m_tlast !== (m_got == ROWS*COLS - 1)) begin
            errors = errors + 1;  $display("FAIL: m_axis tlast wrong at word %0d", m_got);
        end
        if (m_tlast) m_packets = m_packets + 1;
        m_got = m_got + 1;
    end
    // AXI4-Stream rule on m_axis: hold tvalid, tdata and tlast until accepted.
    reg mpv = 0;  reg [31:0] mpd;  reg mpl;
    always @(posedge clk) begin
        if (mpv && !(m_tvalid && m_tdata === mpd && m_tlast === mpl)) begin
            errors = errors + 1;  $display("FAIL: m_axis changed before the handshake");
        end
        mpv <= m_tvalid && !m_tready;  mpd <= m_tdata;  mpl <= m_tlast;
    end

    // stream_start_o must pulse exactly once per STREAM_ARM with SRC_SEL = 2.
    integer start_pulses = 0;
    always @(posedge clk) if (rst_n && stream_start) start_pulses = start_pulses + 1;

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


    // ---------- matrices ----------
    reg signed [15:0] A [0:ROWS-1][0:K-1];
    reg signed [15:0] B [0:K-1][0:COLS-1];
    reg signed [31:0] C_ref [0:ROWS-1][0:COLS-1];
    reg        [31:0] words [0:TOTAL-1];

    task make_case(input integer mode);
        integer r, c, k, v;
        begin
            for (r = 0; r < ROWS; r = r + 1) for (k = 0; k < K; k = k + 1) begin
                v = $random(seed);  A[r][k] = (mode == 2) ? 16'sh8000 : v[15:0];
            end
            for (k = 0; k < K; k = k + 1) for (c = 0; c < COLS; c = c + 1) begin
                v = $random(seed);  B[k][c] = (mode == 2) ? 16'sh8000 : v[15:0];
            end
            for (r = 0; r < ROWS; r = r + 1) for (c = 0; c < COLS; c = c + 1) begin
                C_ref[r][c] = 0;
                for (k = 0; k < K; k = k + 1) C_ref[r][c] = C_ref[r][c] + A[r][k] * B[k][c];
            end
            for (k = 0; k < TOTAL; k = k + 1) words[k] = 0;
            for (k = 0; k < K; k = k + 1)
                for (v = 0; v < ROWS + COLS; v = v + 1)
                    if (v % 2 == 0) words[k*WPK + v/2][15:0]  = (v < ROWS) ? A[v][k] : B[k][v-ROWS];
                    else            words[k*WPK + v/2][31:16] = (v < ROWS) ? A[v][k] : B[k][v-ROWS];
        end
    endtask

    // ---------- run helpers ----------
    reg [31:0] d;  reg [1:0] r;

    task start_and_check(input integer id, input integer check_err);
        integer rr, cc, polls;
        begin
            axi_read(STATUS, d, r);
            if (!d[1] || d[6] || (check_err && d[7])) begin
                errors = errors + 1;
                $display("FAIL case %0d: STATUS 0x%02h after load (need START_READY, loader idle, no error)", id, d[7:0]);
            end
            expect_write(COMMAND, 1, OKAY, "START");
            polls = 0;
            d = 0;
            while (!d[3] && polls < 1000) begin axi_read(STATUS, d, r); polls = polls + 1; end
            if (!d[3]) begin errors = errors + 1; $display("FAIL case %0d: no DONE", id); end
            for (rr = 0; rr < ROWS; rr = rr + 1)
                for (cc = 0; cc < COLS; cc = cc + 1) begin
                    axi_read(RESULT + 4*(rr*COLS + cc), d, r);
                    checks = checks + 1;
                    if (r !== OKAY || $signed(d) !== C_ref[rr][cc]) begin
                        errors = errors + 1;
                        $display("FAIL case %0d C[%0d][%0d] got %0d resp %b expected %0d",
                                 id, rr, cc, $signed(d), r, C_ref[rr][cc]);
                    end
                end
            axi_read(CYCLES, d, r);
            checks = checks + 1;
            if (d !== K + ROWS + COLS + 1) begin
                errors = errors + 1;
                $display("FAIL case %0d: CYCLES=%0d, expected %0d", id, d, K + ROWS + COLS + 1);
            end
            result_stream_check(id);
        end
    endtask

    task result_stream_check(input integer id);
        integer rr, cc, t;
        begin
            m_got = 0;  m_bp = (id % 4 != 0);
            expect_write(COMMAND, 16, OKAY, "RESULT_STREAM");
            m_cmds = m_cmds + 1;
            t = 0;
            while (m_got < ROWS*COLS && t < 40 * ROWS*COLS + 50) begin @(negedge clk); t = t + 1; end
            repeat (2) @(negedge clk);
            axi_read(STATUS, d, r);  checks = checks + 1;
            if (d[8] || m_got !== ROWS*COLS) begin
                errors = errors + 1;
                $display("FAIL case %0d: result stream gave %0d words, RESULT_BUSY=%b", id, m_got, d[8]);
            end
            for (rr = 0; rr < ROWS; rr = rr + 1)
                for (cc = 0; cc < COLS; cc = cc + 1) begin
                    checks = checks + 1;
                    if ($signed(m_words[rr*COLS + cc]) !== C_ref[rr][cc]) begin
                        errors = errors + 1;
                        $display("FAIL case %0d stream C[%0d][%0d] got %0d expected %0d",
                                 id, rr, cc, $signed(m_words[rr*COLS + cc]), C_ref[rr][cc]);
                    end
                end
            m_bp = 0;
        end
    endtask

    task gp_load(input integer id);
        integer w;
        begin
            expect_write(COMMAND, 8, OKAY, "STREAM_ARM (GP)");
            for (w = 0; w < TOTAL; w = w + 1)
                expect_write(LOAD_DATA, words[w], OKAY, "LOAD_DATA");
        end
    endtask

    task stream_send(input integer gaps, input integer tlast_ok);
        integer w;
        begin
            w = 0;
            while (w < TOTAL) begin
                @(negedge clk);
                if (gaps && ($random(seed) % 3 == 0)) tvalid = 0;
                else begin
                    tvalid = 1;  tdata = words[w];  tlast = tlast_ok && (w == TOTAL - 1);
                    if (tready) w = w + 1;
                end
            end
            @(negedge clk);  tvalid = 0;  tlast = 0;
        end
    endtask

    task wait_loader_idle;
        integer t;
        begin
            d = 32'h40;  t = 0;
            while (d[6] && t < 200) begin axi_read(STATUS, d, r); t = t + 1; end
        end
    endtask

    integer n, k2, t_wait;

    // Continuous check: the stream port must never offer ready unless the
    // stream path is selected, or a DMA's words would be taken and dropped.
    integer tready_violations = 0;
    always @(posedge clk)
        if (rst_n && tready && (dut.src_sel != 2'd2))
            tready_violations = tready_violations + 1;

    initial begin
        seed = SEED;
        repeat (4) @(posedge clk);
        @(negedge clk) rst_n = 1;
        $display("gemm_accel_axi_top_tb ROWS=%0d COLS=%0d K=%0d words=%0d", ROWS, COLS, K, TOTAL);

        // Reset values
        axi_read(SRC_SEL, d, r);  if (d !== 0) begin errors = errors + 1; $display("FAIL: SRC_SEL reset %0d", d); end
        axi_read(CYCLES, d, r);   if (d !== 0) begin errors = errors + 1; $display("FAIL: CYCLES reset %0d", d); end

        // 5a. Illegal accesses in legacy mode
        expect_write(COMMAND, 8, SLVERR, "STREAM_ARM with SRC_SEL=0");
        expect_write(LOAD_DATA, 0, SLVERR, "LOAD_DATA with SRC_SEL=0");
        expect_write(SRC_SEL, 3, SLVERR, "SRC_SEL=3");
        expect_write(CYCLES, 0, SLVERR, "write to read-only CYCLES");
        expect_write(COMMAND, 16, SLVERR, "RESULT_STREAM before any DONE");

        // 1. GP push path
        expect_write(SRC_SEL, 1, OKAY, "SRC_SEL=1");
        expect_write(LOAD_DATA, 0, SLVERR, "LOAD_DATA before STREAM_ARM");
        expect_write(COMMAND, 2, SLVERR, "legacy LOAD_BEGIN with SRC_SEL=1");
        expect_write(A_STAGE, 0, SLVERR, "A_STAGE write with SRC_SEL=1");
        @(negedge clk);  checks = checks + 1;
        if (tready) begin errors = errors + 1; $display("FAIL: s_axis_tready high with SRC_SEL=1"); end
        for (n = 0; n < NCASES; n = n + 1) begin
            make_case(n == 0 ? 2 : 0);
            gp_load(n);
            if (n == 0) begin
                expect_write(LOAD_DATA, 0, SLVERR, "extra LOAD_DATA beyond the matrix");
            end
            wait_loader_idle;
            start_and_check(n, 1);
        end
        // Armed but not loaded: START, SRC_SEL change refused
        expect_write(COMMAND, 8, OKAY, "STREAM_ARM");
        expect_write(COMMAND, 1, SLVERR, "START while loader busy");
        expect_write(SRC_SEL, 2, SLVERR, "SRC_SEL change while loader busy");
        make_case(0);
        for (k2 = 0; k2 < TOTAL; k2 = k2 + 1) expect_write(LOAD_DATA, words[k2], OKAY, "LOAD_DATA");
        wait_loader_idle;
        start_and_check(100, 1);

        // 7b. Result stream protection: hold the sink so a packet stays in flight.
        m_hold = 1;  @(negedge clk) m_tready = 0;  m_got = 0;
        expect_write(COMMAND, 16, OKAY, "RESULT_STREAM (sink stalled)");
        m_cmds = m_cmds + 1;
        axi_read(STATUS, d, r);  checks = checks + 1;
        if (!d[8]) begin errors = errors + 1; $display("FAIL: RESULT_BUSY low with a packet in flight"); end
        expect_write(COMMAND, 16, SLVERR, "RESULT_STREAM while a packet is in flight");
        expect_write(COMMAND, 1, SLVERR, "START while a packet is in flight");
        m_hold = 0;
        t_wait = 0;  while (m_got < ROWS*COLS && t_wait < 1000) begin @(negedge clk); t_wait = t_wait + 1; end
        checks = checks + 1;
        for (k2 = 0; k2 < ROWS*COLS; k2 = k2 + 1)
            if ($signed(m_words[k2]) !== C_ref[k2 / COLS][k2 % COLS]) begin
                errors = errors + 1;  $display("FAIL: stalled packet word %0d", k2);
            end
        // STREAM_ARM clears DONE_STICKY: results may no longer be streamed.
        expect_write(COMMAND, 8, OKAY, "STREAM_ARM (GP, then abandon)");
        expect_write(COMMAND, 16, SLVERR, "RESULT_STREAM after STREAM_ARM");
        for (k2 = 0; k2 < TOTAL; k2 = k2 + 1) expect_write(LOAD_DATA, words[k2], OKAY, "LOAD_DATA");
        wait_loader_idle;
        start_and_check(101, 1);

        // 2. Stream path, random gaps
        expect_write(SRC_SEL, 2, OKAY, "SRC_SEL=2");
        expect_write(LOAD_DATA, 0, SLVERR, "LOAD_DATA with SRC_SEL=2");
        for (n = 0; n < NCASES; n = n + 1) begin
            make_case(n == 0 ? 2 : 0);
            expect_write(COMMAND, 8, OKAY, "STREAM_ARM (stream)");
            stream_send(n % 2, 1);
            wait_loader_idle;
            start_and_check(200 + n, 1);
        end

        // 4. LOAD_CYCLES for a gap-free stream
        make_case(0);
        expect_write(COMMAND, 8, OKAY, "STREAM_ARM (gap-free)");
        stream_send(0, 1);
        wait_loader_idle;
        axi_read(LOAD_CYCLES, d, r);  checks = checks + 1;
        $display("Gap-free stream: LOAD_CYCLES=%0d (expected %0d)", d, TOTAL + 4);
        if (d !== TOTAL + 4) begin errors = errors + 1; $display("FAIL: LOAD_CYCLES"); end
        start_and_check(300, 1);

        // 6. Missing tlast
        make_case(0);
        expect_write(COMMAND, 8, OKAY, "STREAM_ARM (no tlast)");
        stream_send(0, 0);
        wait_loader_idle;
        axi_read(STATUS, d, r);  checks = checks + 1;
        if (!d[7]) begin errors = errors + 1; $display("FAIL: LOADER_ERR not set without tlast"); end

        // 3. Back to legacy, one full load through the staging registers
        expect_write(SRC_SEL, 0, OKAY, "SRC_SEL=0");
        @(negedge clk);  checks = checks + 1;
        if (tready) begin errors = errors + 1; $display("FAIL: s_axis_tready high with SRC_SEL=0"); end
        make_case(0);
        expect_write(COMMAND, 2, OKAY, "LOAD_BEGIN");
        for (k2 = 0; k2 < K; k2 = k2 + 1) begin : legacy_k
            integer q;
            expect_write(LOAD_INDEX, k2, OKAY, "LOAD_INDEX");
            for (q = 0; q < ROWS; q = q + 1) expect_write(A_STAGE + 4*q, {16'd0, A[q][k2]}, OKAY, "A_STAGE");
            for (q = 0; q < COLS; q = q + 1) expect_write(B_STAGE + 4*q, {16'd0, B[k2][q]}, OKAY, "B_STAGE");
            expect_write(COMMAND, 4, OKAY, "COMMIT");
        end
        start_and_check(400, 0);

        checks = checks + 1;
        // Stream-path arms: NCASES + gap-free + no-tlast
        if (start_pulses !== NCASES + 2) begin
            errors = errors + 1;
            $display("FAIL: stream_start_o pulsed %0d times, expected %0d", start_pulses, NCASES + 2);
        end
        checks = checks + 1;
        checks = checks + 1;
        if (m_packets !== m_cmds) begin
            errors = errors + 1;
            $display("FAIL: %0d result packets for %0d accepted RESULT_STREAM commands", m_packets, m_cmds);
        end
        checks = checks + 1;
        if (tready_violations) begin
            errors = errors + 1;
            $display("FAIL: s_axis_tready high on %0d edges with SRC_SEL != 2", tready_violations);
        end
        if (errors == 0) $display("ALL UNIFIED TOP TESTS PASSED (%0d checks)", checks);
        else             $display("UNIFIED TOP TESTS FAILED: %0d errors", errors);
        $finish;
    end

    initial begin #20000000; $display("FAIL: global timeout"); $finish; end
endmodule
