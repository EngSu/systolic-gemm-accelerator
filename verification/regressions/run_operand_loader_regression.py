#!/usr/bin/env python3
"""Run operand_loader_tb (loader + os_gemm_banked_top) over several shapes.

Run from anywhere:
    python3 verification/regressions/run_operand_loader_regression.py

Needs iverilog and vvp on the PATH. Uses the shipped synchronous-reset PE
(rtl/pe/experimental/pe_os_sync.v). Does not modify any file.
"""
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

# (ROWS, COLS, K): square, odd ROWS+COLS (padding), long K, 1x1x1, deep K
CONFIGS = [(4, 4, 4), (3, 4, 5), (5, 2, 3), (2, 2, 7), (1, 1, 1), (4, 4, 16)]

SOURCES = [
    "rtl/pe/experimental/pe_os_sync.v",
    "rtl/array/os/os_array_param.v",
    "rtl/memory/gemm_sync_bank.v",
    "rtl/control/os_mem_prefetch_ctrl.v",
    "rtl/top/os_gemm_banked_top.v",
    "rtl/loader/operand_loader.v",
    "tb/loader/operand_loader_tb.v",
]


def run(rows, cols, k, out_dir):
    vvp_file = Path(out_dir) / "operand_loader_{}x{}x{}.vvp".format(rows, cols, k)
    compile_cmd = ["iverilog", "-g2012", "-s", "operand_loader_tb",
                   "-P", "operand_loader_tb.ROWS={}".format(rows),
                   "-P", "operand_loader_tb.COLS={}".format(cols),
                   "-P", "operand_loader_tb.K={}".format(k),
                   "-o", str(vvp_file)] + SOURCES
    subprocess.run(compile_cmd, cwd=str(ROOT), check=True)
    result = subprocess.run(["vvp", "-n", str(vvp_file)], cwd=str(ROOT),
                            text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    return result.stdout


def main():
    failures = 0
    with tempfile.TemporaryDirectory() as out_dir:
        for rows, cols, k in CONFIGS:
            out = run(rows, cols, k, out_dir)
            passed = "ALL OPERAND LOADER TESTS PASSED" in out
            latency = [l for l in out.splitlines() if l.startswith("Gap-free load")]
            print("{} ROWS={} COLS={} K={} | {}".format(
                "PASS" if passed else "FAIL", rows, cols, k,
                latency[0] if latency else "no latency line"))
            if not passed:
                failures += 1
                print(out)
    if failures:
        print("{} of {} configurations FAILED".format(failures, len(CONFIGS)))
        return 1
    print("ALL {} OPERAND LOADER CONFIGURATIONS PASSED".format(len(CONFIGS)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
