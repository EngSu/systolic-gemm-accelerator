////////////////////////////////////////////////////////////////////////////////
// Author:        Sumaia A
// Project:       systolic-gemm-accelerator
// Testbench:     bram_stream_reader_tb
// Description:   bram_stream_reader against a block-RAM model with
//                READ_LATENCY clocks of read latency. Checks, over several
//                runs: every word arrives once, in order, unchanged; tlast is
//                high on the last word only; random back-pressure loses
//                nothing; tvalid never drops while waiting for tready (AXI4-
//                Stream rule) and rises without waiting for tready; a start in
//                the middle of a transfer is ignored; with tready held
//                high the transfer takes NUM_WORDS + READ_LATENCY + 2 clocks
//                (start register, read latency, FIFO stage, one word per clock).
// Parameters:    NUM_WORDS, READ_LATENCY, SEED.
////////////////////////////////////////////////////////////////////////////////
`timescale 1ns/1ps
module bram_stream_reader_tb;
    parameter integer NUM_WORDS = 16, READ_LATENCY = 1, SEED = 7;
    reg clk = 0;  always #5 clk = ~clk;
    reg rst_n = 0, start = 0, tready = 0;
    wire busy, en, tvalid, tlast, bclk, brst;
    wire [31:0] addr, din, tdata;
    wire [3:0] we;
    reg  [31:0] mem [0:NUM_WORDS-1];
    reg  [31:0] dpipe [0:READ_LATENCY-1];
    integer seed, errors = 0, i, run, got, t0, cyc;

    bram_stream_reader #(.NUM_WORDS(NUM_WORDS), .READ_LATENCY(READ_LATENCY),
                         .FIFO_DEPTH(READ_LATENCY + 3)) dut (
        .clk(clk), .rst_n(rst_n), .start(start), .busy(busy),
        .bram_addr(addr), .bram_clk(bclk), .bram_din(din), .bram_dout(dpipe[READ_LATENCY-1]),
        .bram_en(en), .bram_rst(brst), .bram_we(we),
        .m_axis_tdata(tdata), .m_axis_tvalid(tvalid), .m_axis_tready(tready), .m_axis_tlast(tlast));

    // RAM model: data for the address sampled at an edge appears READ_LATENCY edges later.
    always @(posedge clk) begin : ram
        integer s;
        for (s = READ_LATENCY - 1; s > 0; s = s - 1) dpipe[s] <= dpipe[s-1];
        dpipe[0] <= en ? mem[addr[31:2]] : 32'hDEAD_BEEF;
        if (en && (addr[1:0] != 0 || addr[31:2] >= NUM_WORDS)) begin
            errors = errors + 1;  $display("FAIL: bad BRAM address 0x%08h", addr);
        end
        if (we != 0) begin errors = errors + 1; $display("FAIL: reader wrote the BRAM"); end
    end

    // AXI4-Stream rule: once tvalid is high it stays high, with stable data, until accepted.
    reg pv = 0;  reg [31:0] pd;  reg pl;
    always @(posedge clk) begin
        if (pv && !(tvalid && tdata === pd && tlast === pl)) begin
            errors = errors + 1;  $display("FAIL: tvalid/tdata changed before the handshake");
        end
        pv <= tvalid && !tready;  pd <= tdata;  pl <= tlast;
    end

    // Collector
    always @(posedge clk) if (rst_n && tvalid && tready) begin
        if (tdata !== mem[got]) begin errors = errors + 1; $display("FAIL run %0d word %0d: 0x%08h vs 0x%08h", run, got, tdata, mem[got]); end
        if (tlast !== (got == NUM_WORDS - 1)) begin errors = errors + 1; $display("FAIL run %0d: tlast wrong at word %0d", run, got); end
        got = got + 1;
    end

    task go(input integer bp);   // bp: 0 = tready always high, 1 = random
        integer t, pulsed;
        begin
            pulsed = 0;
            for (i = 0; i < NUM_WORDS; i = i + 1) mem[i] = $random(seed);
            got = 0;
            @(negedge clk) start = 1;  t0 = $time;
            @(negedge clk) start = 0;
            // Run 1: a compliant source raises tvalid without waiting for tready.
            if (run == 1) begin
                tready = 0;
                repeat (READ_LATENCY + 6) @(negedge clk);
                if (!tvalid) begin errors = errors + 1; $display("FAIL: tvalid waits for tready"); end
            end
            t = 0;
            while (got < NUM_WORDS && t < 10000) begin
                @(negedge clk);  tready = bp ? ($random(seed) % 3 != 0) : 1'b1;  t = t + 1;
                // Run 2: a start pulse in the middle of a transfer must be ignored.
                // tready is held low on that clock so no handshake can mask a restart.
                start = (run == 2) && !pulsed && (got == NUM_WORDS / 2) && busy;
                if (start) begin pulsed = 1; tready = 0; end
            end
            start = 0;
            t = 0;
            while (busy && t < 50) begin @(negedge clk); t = t + 1; end
            if (busy) begin errors = errors + 1; $display("FAIL run %0d: still busy after the last word", run); end
            cyc = ($time - t0) / 10;
            repeat (3) @(negedge clk);
            if (got != NUM_WORDS) begin errors = errors + 1; $display("FAIL run %0d: got %0d words", run, got); end
            if (tvalid)           begin errors = errors + 1; $display("FAIL run %0d: extra word after the last", run); end
        end
    endtask

    initial begin
        seed = SEED;
        repeat (3) @(posedge clk);  @(negedge clk) rst_n = 1;
        tready = 1;
        run = 0;  go(0);
        $display("bram_stream_reader_tb N=%0d L=%0d: no back-pressure, start to idle = %0d clocks (expected %0d)",
                 NUM_WORDS, READ_LATENCY, cyc, NUM_WORDS + READ_LATENCY + 2);
        if (cyc != NUM_WORDS + READ_LATENCY + 2) begin errors = errors + 1; $display("FAIL: throughput"); end
        for (run = 1; run < 8; run = run + 1) go(1);
        if (errors == 0) $display("ALL BRAM STREAM READER TESTS PASSED");
        else             $display("BRAM STREAM READER TESTS FAILED: %0d errors", errors);
        $finish;
    end
    initial begin #2000000; $display("FAIL: timeout"); $finish; end
endmodule
