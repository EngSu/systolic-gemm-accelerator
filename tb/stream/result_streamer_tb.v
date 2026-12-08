////////////////////////////////////////////////////////////////////////////////
// Author:        Sumaia A
// Project:       systolic-gemm-accelerator
// Testbench:     result_streamer_tb
// Description:   result_streamer alone. Over NRUNS packets, with random
//                back-pressure on most runs, checks: every word arrives once,
//                in order, unchanged; tlast on the last word only; exactly
//                NUM_WORDS beats per start; tvalid, tdata and tlast hold while
//                waiting for tready and tvalid rises without waiting for it
//                (AXI4-Stream rule); a start while busy is ignored; with
//                tready held high, start on edge 0 gives the last beat on
//                edge NUM_WORDS and busy low after it; busy is high whenever
//                tvalid is.
// Parameters:    NUM_WORDS, NRUNS, SEED.
////////////////////////////////////////////////////////////////////////////////
`timescale 1ns/1ps
module result_streamer_tb;
    parameter integer NUM_WORDS = 16, NRUNS = 12, SEED = 20261208;
    reg clk = 0;  always #5 clk = ~clk;
    reg rst_n = 0, start = 0, tready = 0;
    reg  [NUM_WORDS*32-1:0] data = 0;
    wire busy, tvalid, tlast;
    wire [31:0] tdata;
    integer seed, errors = 0, checks = 0, run, got, i, edges, bp;
    time t0, t_last;

    result_streamer #(.NUM_WORDS(NUM_WORDS)) dut (
        .clk(clk), .rst_n(rst_n), .start(start), .data_flat(data), .busy(busy),
        .m_tvalid(tvalid), .m_tready(tready), .m_tdata(tdata), .m_tlast(tlast));

    // AXI4-Stream rule: once tvalid is high it stays high, with stable data, until accepted.
    reg pv = 0;  reg [31:0] pd;  reg pl;
    always @(posedge clk) begin
        if (pv && !(tvalid && tdata === pd && tlast === pl)) begin
            errors = errors + 1;  $display("FAIL: tvalid/tdata/tlast changed before the handshake");
        end
        pv <= tvalid && !tready;  pd <= tdata;  pl <= tlast;
    end

    // busy must cover every word still to be accepted (the top uses it to
    // refuse START, which would change the results mid-packet).
    always @(posedge clk) if (rst_n && tvalid && !busy) begin
        errors = errors + 1;  $display("FAIL: tvalid high while busy is low");
    end

    // Collector
    always @(posedge clk) if (rst_n && tvalid && tready) begin
        checks = checks + 1;
        if (got >= NUM_WORDS) begin errors = errors + 1; $display("FAIL run %0d: extra beat", run); end
        else begin
            if (tdata !== data[got*32 +: 32]) begin
                errors = errors + 1;  $display("FAIL run %0d word %0d: 0x%08h vs 0x%08h", run, got, tdata, data[got*32 +: 32]);
            end
            if (tlast !== (got == NUM_WORDS - 1)) begin
                errors = errors + 1;  $display("FAIL run %0d: tlast wrong at word %0d", run, got);
            end
        end
        if (got == NUM_WORDS - 1) t_last = $time;
        got = got + 1;
    end

    // Random back-pressure, driven on the falling edge; tready may also be
    // high with tvalid low (a ready sink), so tvalid must not depend on it.
    always @(negedge clk) tready <= bp ? ($random(seed) % 3 != 0) : 1'b1;

    task pulse_start;
        begin @(negedge clk) start = 1;  @(negedge clk) start = 0; end
    endtask

    initial begin
        seed = SEED;  bp = 0;
        repeat (3) @(posedge clk);  @(negedge clk) rst_n = 1;
        $display("result_streamer_tb NUM_WORDS=%0d", NUM_WORDS);
        @(negedge clk);
        checks = checks + 1;
        if (tvalid || busy) begin errors = errors + 1; $display("FAIL: tvalid or busy after reset"); end

        for (run = 0; run < NRUNS; run = run + 1) begin
            for (i = 0; i < NUM_WORDS; i = i + 1) data[i*32 +: 32] = $random(seed);
            got = 0;
            bp = (run % 3 != 0);              // runs 0, 3, 6, ... without back-pressure
            if (!bp) begin
                // Timing: start sampled on edge 0, last beat on edge NUM_WORDS.
                @(negedge clk) start = 1;
                @(posedge clk);  t0 = $time;
                @(negedge clk) start = 0;
                i = 0;
                while (got < NUM_WORDS && i < 4 * NUM_WORDS + 10) begin @(negedge clk); i = i + 1; end
                edges = (t_last - t0) / 10;
                checks = checks + 1;
                if (edges !== NUM_WORDS) begin
                    errors = errors + 1;  $display("FAIL run %0d: %0d edges to the last beat, expected %0d", run, edges, NUM_WORDS);
                end
                checks = checks + 1;
                if (busy || tvalid) begin errors = errors + 1; $display("FAIL run %0d: busy after the last beat", run); end
            end else begin
                pulse_start;
                // A start in the middle of the packet must be ignored.
                if (NUM_WORDS > 2) begin
                    repeat (2) @(negedge clk);
                    start = 1;  @(negedge clk) start = 0;
                end
                i = 0;
                while (busy && i < 20 * NUM_WORDS + 50) begin @(negedge clk); i = i + 1; end
                repeat (3) @(negedge clk);
            end
            checks = checks + 1;
            if (got !== NUM_WORDS) begin
                errors = errors + 1;  $display("FAIL run %0d: %0d beats, expected %0d", run, got, NUM_WORDS);
            end
            repeat ($random(seed) & 3) @(negedge clk);
        end

        // Hold tready low for a while: tvalid must rise and wait.
        bp = 0;  got = 0;  run = NRUNS;
        force tready = 1'b0;
        pulse_start;
        repeat (5) @(negedge clk);
        checks = checks + 1;
        if (!tvalid || got != 0) begin errors = errors + 1; $display("FAIL: tvalid must rise and hold with tready low"); end
        release tready;
        i = 0;  while (busy && i < 10 * NUM_WORDS) begin @(negedge clk); i = i + 1; end
        checks = checks + 1;
        if (got !== NUM_WORDS) begin errors = errors + 1; $display("FAIL: stalled packet gave %0d beats", got); end

        if (errors == 0) $display("ALL RESULT STREAMER TESTS PASSED (%0d checks)", checks);
        else             $display("RESULT STREAMER TESTS FAILED: %0d errors", errors);
        $finish;
    end
    initial begin #5000000; $display("FAIL: global timeout"); $finish; end
endmodule
