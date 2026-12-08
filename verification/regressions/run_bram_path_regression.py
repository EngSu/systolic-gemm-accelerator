#!/usr/bin/env python3
"""Regression for the BRAM variant (M4b).

Run from anywhere:
    python3 verification/regressions/run_bram_path_regression.py

Part 1: tb/stream/bram_stream_reader_tb.v, the reader alone against a block-RAM
        model, word counts 1/7/16/64 x read latency 1/2/3, with random
        back-pressure and AXI4-Stream rule checks.
Part 2: tb/stream/bram_path_tb.v, RAM model -> bram_stream_reader ->
        gemm_accel_axi_top, driven over AXI4-Lite, results checked.
Needs iverilog and vvp on the PATH. Uses the shipped pe_os_sync.v.
"""
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CORE = [
    "rtl/pe/experimental/pe_os_sync.v",
    "rtl/array/os/os_array_param.v",
    "rtl/memory/gemm_sync_bank.v",
    "rtl/control/os_mem_prefetch_ctrl.v",
    "rtl/top/os_gemm_banked_top.v",
    "rtl/loader/operand_loader.v",
    "rtl/stream/result_streamer.v",
    "rtl/axi/gemm_accel_axi_top.v",
]
READER = "rtl/stream/bram_stream_reader.v"
READER_CASES = [(n, l) for n in (1, 7, 16, 64) for l in (1, 2, 3)]          # (NUM_WORDS, READ_LATENCY)
PATH_CASES = [(4, 4, 64, 1), (4, 4, 255, 1), (4, 4, 4, 1), (4, 4, 4, 2), (3, 4, 5, 1), (1, 1, 1, 1),
              (5, 2, 3, 3), (4, 4, 16, 1)]                                   # (ROWS, COLS, K, READ_LATENCY)


def sim(top, params, files, out_dir):
    vvp = Path(out_dir) / (top + ".vvp")
    cmd = ["iverilog", "-g2012", "-s", top, "-o", str(vvp)]
    for name, value in params:
        cmd += ["-P", "{}.{}={}".format(top, name, value)]
    subprocess.run(cmd + files, cwd=str(ROOT), check=True)
    return subprocess.run(["vvp", "-n", str(vvp)], cwd=str(ROOT), text=True,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT).stdout


def main():
    fails = 0
    with tempfile.TemporaryDirectory() as out:
        for n, l in READER_CASES:
            log = sim("bram_stream_reader_tb", [("NUM_WORDS", n), ("READ_LATENCY", l)],
                      [READER, "tb/stream/bram_stream_reader_tb.v"], out)
            ok = "ALL BRAM STREAM READER TESTS PASSED" in log
            print("{} reader     NUM_WORDS={:<3} READ_LATENCY={}".format("PASS" if ok else "FAIL", n, l))
            if not ok:
                fails += 1
                print(log)
        for r, c, k, l in PATH_CASES:
            log = sim("bram_path_tb", [("ROWS", r), ("COLS", c), ("K", k), ("READ_LATENCY", l)],
                      CORE + [READER, "tb/stream/bram_path_tb.v"], out)
            ok = "ALL BRAM PATH TESTS PASSED" in log
            lc = [x for x in log.splitlines() if x.startswith("LOAD_CYCLES")]
            print("{} BRAM path  ROWS={} COLS={} K={} L={} | {}".format(
                "PASS" if ok else "FAIL", r, c, k, l, lc[0] if lc else "no LOAD_CYCLES line"))
            if not ok:
                fails += 1
                print(log)
    total = len(READER_CASES) + len(PATH_CASES)
    if fails:
        print("{} of {} runs FAILED".format(fails, total))
        return 1
    print("ALL {} BRAM PATH REGRESSION RUNS PASSED".format(total))
    return 0


if __name__ == "__main__":
    sys.exit(main())
