#!/usr/bin/env python3
"""Regression for rtl/axi/gemm_accel_axi_top.v (the unified accelerator top).

Run from anywhere:
    python3 verification/regressions/run_unified_top_regression.py

Part 1: the unchanged Stage 13 testbench (tb/integration/os_axi4lite_gemm_tb.v)
        runs on the new top through tb/axi/legacy_shim_os_gemm_axi_lite_top.v,
        so the legacy register path must behave exactly as before.
Part 2: tb/axi/gemm_accel_axi_top_tb.v tests the GP push path, the AXI4-Stream
        path, the cycle counters and the new SLVERR rules.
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
LEGACY_SHAPES = [(2, 2, 2), (3, 3, 3), (4, 4, 4), (2, 4, 3)]          # (ROWS, K, COLS)
NEW_SHAPES = [(4, 4, 64), (4, 4, 255), (4, 4, 4), (3, 4, 5), (2, 2, 2), (1, 1, 1), (5, 2, 3), (4, 4, 16)]  # (ROWS, COLS, K)


def sim(top, params, extra, out_dir, tag):
    vvp = Path(out_dir) / (tag + ".vvp")
    cmd = ["iverilog", "-g2012", "-s", top, "-o", str(vvp)]
    for name, value in params:
        cmd += ["-P", "{}.{}={}".format(top, name, value)]
    subprocess.run(cmd + CORE + extra, cwd=str(ROOT), check=True)
    res = subprocess.run(["vvp", "-n", str(vvp)], cwd=str(ROOT), text=True,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    return res.stdout


def main():
    fails = 0
    with tempfile.TemporaryDirectory() as out:
        for m, k, n in LEGACY_SHAPES:
            log = sim("os_axi4lite_gemm_tb", [("ROWS", m), ("K", k), ("COLS", n)],
                      ["tb/axi/legacy_shim_os_gemm_axi_lite_top.v",
                       "tb/integration/os_axi4lite_gemm_tb.v"], out, "legacy")
            ok = "ALL STAGE 13 AXI4-LITE TESTS PASSED" in log
            print("{} legacy path   M={} K={} N={}".format("PASS" if ok else "FAIL", m, k, n))
            if not ok:
                fails += 1
                print(log)
        for r, c, k in NEW_SHAPES:
            log = sim("gemm_accel_axi_top_tb", [("ROWS", r), ("COLS", c), ("K", k)],
                      ["tb/axi/gemm_accel_axi_top_tb.v"], out, "unified")
            ok = "ALL UNIFIED TOP TESTS PASSED" in log
            checks = [l for l in log.splitlines() if "PASSED" in l or "FAILED" in l]
            print("{} unified paths ROWS={} COLS={} K={} | {}".format(
                "PASS" if ok else "FAIL", r, c, k, checks[-1] if checks else "no summary"))
            if not ok:
                fails += 1
                print(log)
    total = len(LEGACY_SHAPES) + len(NEW_SHAPES)
    if fails:
        print("{} of {} runs FAILED".format(fails, total))
        return 1
    print("ALL {} UNIFIED TOP REGRESSION RUNS PASSED".format(total))
    return 0


if __name__ == "__main__":
    sys.exit(main())
