////////////////////////////////////////////////////////////////////////////////
// Author:        Sumaia A
// Project:       systolic-gemm-accelerator
// Testbench:     operand_loader_tb
// Description:   operand_loader feeding the real os_gemm_banked_top (compiled
//                with rtl/pe/experimental/pe_os_sync.v). Packs random signed
//                matrices into the stream format, loads them with random
//                valid gaps, runs the core and checks every C element against
//                a 32-bit wrapping reference computed in the testbench.
// Checks:        1. NCASES random loads (case 0 = extreme values, forces wrap)
//                2. a reload without reset gives the new result
//                3. arm while the core is busy is ignored
//                4. a missing tlast sets err_len; a correct one does not
//                5. a gap-free load takes TOTAL_WORDS + 3 cycles (arm to done)
// Parameters:    ROWS, COLS, K, NCASES, SEED (override with iverilog -P).
////////////////////////////////////////////////////////////////////////////////

`timescale 1ns/1ps

module operand_loader_tb;
    parameter integer ROWS   = 4;
    parameter integer COLS   = 4;
    parameter integer K      = 4;
    parameter integer NCASES = 20;
    parameter integer SEED   = 20261204;

    localparam integer DW          = 16;
    localparam integer AW          = 32;
    localparam integer ADDR_WIDTH  = (K <= 1) ? 1 : $clog2(K);
    localparam integer WORDS_PER_K = (ROWS + COLS + 1) / 2;
    localparam integer TOTAL_WORDS = K * WORDS_PER_K;

    reg clk = 1'b0;
    always #5 clk = ~clk;
    reg rst_n = 1'b0;

    // Loader <-> stream
    reg         arm = 1'b0;
    reg         s_tvalid = 1'b0;
    reg  [31:0] s_tdata = 32'd0;
    reg         s_tlast = 1'b0;
    wire        s_tready, ld_busy, ld_done, ld_err;

    // Loader <-> core
    wire                   load_begin, a_wr_en, b_wr_en;
    wire [ADDR_WIDTH-1:0]  wr_addr;
    wire [ROWS*DW-1:0]     a_wr_data_flat;
    wire [COLS*DW-1:0]     b_wr_data_flat;
    wire                   load_ready, start_ready, busy, done;
    wire [ROWS*COLS*AW-1:0] c_flat;
    reg                    start = 1'b0;

    operand_loader #(.DATA_WIDTH(DW), .ROWS(ROWS), .COLS(COLS), .K(K)) dut_loader (
        .clk(clk), .rst_n(rst_n),
        .arm(arm), .busy(ld_busy), .done(ld_done), .err_len(ld_err),
        .s_tvalid(s_tvalid), .s_tready(s_tready), .s_tdata(s_tdata), .s_tlast(s_tlast),
        .core_load_ready(load_ready), .load_begin(load_begin),
        .a_wr_en(a_wr_en), .b_wr_en(b_wr_en), .wr_addr(wr_addr),
        .a_wr_data_flat(a_wr_data_flat), .b_wr_data_flat(b_wr_data_flat)
    );

    os_gemm_banked_top #(.DATA_WIDTH(DW), .ACC_WIDTH(AW),
                         .ROWS(ROWS), .COLS(COLS), .K(K)) dut_core (
        .clk(clk), .rst_n(rst_n), .start(start), .load_begin(load_begin),
        .a_wr_en(a_wr_en), .b_wr_en(b_wr_en), .wr_addr(wr_addr),
        .a_wr_data_flat(a_wr_data_flat), .b_wr_data_flat(b_wr_data_flat),
        .load_ready(load_ready), .start_ready(start_ready),
        .busy(busy), .done(done), .c_flat(c_flat)
    );

    // Matrices, stream image and reference
    reg signed [DW-1:0] A [0:ROWS-1][0:K-1];
    reg signed [DW-1:0] B [0:K-1][0:COLS-1];
    reg signed [AW-1:0] C_ref [0:ROWS-1][0:COLS-1];
    reg        [31:0]   words [0:TOTAL_WORDS-1];

    integer seed;
    integer errors = 0;
    integer checks = 0;

    function signed [DW-1:0] rand16(input integer mode);
        integer v;
        begin
            v = $random(seed);
            if (mode == 2)            // all -32768: every product is 2^30
                rand16 = 16'sh8000;
            else if (mode == 1)       // random extremes
                rand16 = v[0] ? 16'sh7FFF : 16'sh8000;
            else
                rand16 = v[DW-1:0];
        end
    endfunction

    task make_case(input integer mode);
        integer r, c, k;
        begin
            for (r = 0; r < ROWS; r = r + 1)
                for (k = 0; k < K; k = k + 1)
                    A[r][k] = rand16(mode);
            for (k = 0; k < K; k = k + 1)
                for (c = 0; c < COLS; c = c + 1)
                    B[k][c] = rand16(mode);
        end
    endtask

    // Reference: product sign-extended to 32 bits, sum wraps modulo 2^32.
    task compute_ref;
        integer r, c, k;
        reg signed [AW-1:0] acc;
        begin
            for (r = 0; r < ROWS; r = r + 1)
                for (c = 0; c < COLS; c = c + 1) begin
                    acc = 0;
                    for (k = 0; k < K; k = k + 1)
                        acc = acc + A[r][k] * B[k][c];
                    C_ref[r][c] = acc;
                end
        end
    endtask

    // Pack in the loader's documented order.
    task pack_words;
        integer k, i, w, slot;
        reg [DW-1:0] v;
        begin
            for (w = 0; w < TOTAL_WORDS; w = w + 1) words[w] = 32'd0;
            for (k = 0; k < K; k = k + 1)
                for (i = 0; i < ROWS + COLS; i = i + 1) begin
                    v = (i < ROWS) ? A[i][k] : B[k][i - ROWS];
                    w = k * WORDS_PER_K + i / 2;
                    slot = i % 2;
                    if (slot == 0) words[w][15:0]  = v;
                    else           words[w][31:16] = v;
                end
        end
    endtask

    // Pulse arm for one cycle.
    task do_arm;
        begin
            @(negedge clk) arm = 1'b1;
            @(negedge clk) arm = 1'b0;
        end
    endtask

    // Send the stream. gaps: 0 = none, 1 = random idle cycles.
    // tlast_ok: 1 = tlast on the final word only, 0 = never asserted.
    task send_stream(input integer gaps, input integer tlast_ok);
        integer w;
        begin
            w = 0;
            while (w < TOTAL_WORDS) begin
                @(negedge clk);
                if (gaps && ($random(seed) % 3 == 0)) begin
                    s_tvalid = 1'b0;
                end else begin
                    s_tvalid = 1'b1;
                    s_tdata  = words[w];
                    s_tlast  = tlast_ok && (w == TOTAL_WORDS - 1);
                    // s_tready only changes on a clock edge, so its value now
                    // says whether the coming edge accepts this word.
                    if (s_tready) w = w + 1;
                end
            end
            @(negedge clk);
            s_tvalid = 1'b0;
            s_tlast  = 1'b0;
        end
    endtask

    task wait_loader_done;
        integer t;
        begin
            t = 0;
            while (!ld_done && t < 10000) begin @(posedge clk); t = t + 1; end
            if (!ld_done) begin
                $display("FAIL: loader done timeout");
                errors = errors + 1;
            end
        end
    endtask

    task run_core;
        integer t;
        begin
            @(negedge clk);
            if (!start_ready) begin
                $display("FAIL: start_ready low after a complete load");
                errors = errors + 1;
            end
            start = 1'b1;
            @(negedge clk) start = 1'b0;
            t = 0;
            while (!done && t < 10000) begin @(posedge clk); t = t + 1; end
            if (!done) begin
                $display("FAIL: core done timeout");
                errors = errors + 1;
            end
            @(negedge clk);
        end
    endtask

    task check_c(input integer case_id);
        integer r, c;
        reg signed [AW-1:0] got;
        begin
            for (r = 0; r < ROWS; r = r + 1)
                for (c = 0; c < COLS; c = c + 1) begin
                    got = c_flat[(r*COLS + c)*AW +: AW];
                    checks = checks + 1;
                    if (got !== C_ref[r][c]) begin
                        errors = errors + 1;
                        $display("FAIL case=%0d C[%0d][%0d] got=%0d expected=%0d",
                                 case_id, r, c, got, C_ref[r][c]);
                    end
                end
        end
    endtask

    task load_and_check(input integer case_id, input integer mode, input integer gaps);
        begin
            make_case(mode);
            compute_ref;
            pack_words;
            fork
                do_arm;
                send_stream(gaps, 1);
            join
            wait_loader_done;
            if (ld_err) begin
                $display("FAIL case=%0d: err_len set on a correct stream", case_id);
                errors = errors + 1;
            end
            run_core;
            check_c(case_id);
        end
    endtask

    integer n, t_arm, cycles;

    initial begin
        seed = SEED;
        repeat (3) @(posedge clk);
        @(negedge clk) rst_n = 1'b1;

        $display("operand_loader_tb ROWS=%0d COLS=%0d K=%0d words=%0d seed=%0d",
                 ROWS, COLS, K, TOTAL_WORDS, SEED);

        // 1 and 2: random loads back to back, no reset between them.
        for (n = 0; n < NCASES; n = n + 1)
            load_and_check(n, (n == 0) ? 2 : ((n == 1) ? 1 : 0), (n % 2));

        // 3: arm while the core is busy must be ignored.
        make_case(0); compute_ref; pack_words;
        fork do_arm; send_stream(0, 1); join
        wait_loader_done;
        @(negedge clk) start = 1'b1;
        @(negedge clk) start = 1'b0;
        if (!busy) begin $display("FAIL: core not busy after start"); errors = errors + 1; end
        @(negedge clk) arm = 1'b1;
        @(negedge clk) arm = 1'b0;
        @(posedge clk);
        if (ld_busy) begin
            $display("FAIL: loader armed while the core was busy");
            errors = errors + 1;
        end
        while (!done) @(posedge clk);
        @(negedge clk);
        check_c(1000);

        // 4: missing tlast sets err_len.
        make_case(0); compute_ref; pack_words;
        fork do_arm; send_stream(0, 0); join
        wait_loader_done;
        if (!ld_err) begin
            $display("FAIL: err_len not set when tlast was missing");
            errors = errors + 1;
        end

        // 5: gap-free load latency, arm sampled to done high.
        make_case(0); compute_ref; pack_words;
        @(negedge clk) arm = 1'b1;
        @(posedge clk) t_arm = $time;
        @(negedge clk) arm = 1'b0;
        send_stream(0, 1);
        while (!ld_done) @(posedge clk);
        cycles = ($time - t_arm) / 10;
        $display("Gap-free load: %0d words, %0d cycles from arm to done", TOTAL_WORDS, cycles);
        if (cycles != TOTAL_WORDS + 3) begin
            $display("FAIL: expected %0d cycles", TOTAL_WORDS + 3);
            errors = errors + 1;
        end
        if (ld_err) begin $display("FAIL: err_len after correct stream"); errors = errors + 1; end
        run_core;
        check_c(2000);

        if (errors == 0)
            $display("ALL OPERAND LOADER TESTS PASSED (%0d C checks)", checks);
        else
            $display("OPERAND LOADER TESTS FAILED: %0d errors", errors);
        $finish;
    end

    initial begin
        #5000000;
        $display("FAIL: global timeout");
        $finish;
    end
endmodule
