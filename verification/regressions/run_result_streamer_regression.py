#!/usr/bin/env python3
"""Regression and mutation check for rtl/stream/result_streamer.v.

Part 1: tb/stream/result_streamer_tb.v at NUM_WORDS 1, 2, 3, 16 and 64.
Part 2: mutation check. Each mutant is a copy of the RTL with one deliberate
bug; the testbench must FAIL on every one at NUM_WORDS = 16. A mutant that
passes means a gap in the testbench.

Needs iverilog and vvp on the PATH. Run from anywhere.
"""
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
RTL = ROOT / "rtl/stream/result_streamer.v"
TB = ROOT / "tb/stream/result_streamer_tb.v"
SIZES = (1, 2, 3, 16, 64)
PASS_LINE = "ALL RESULT STREAMER TESTS PASSED"

# (name, original text, mutated text)
MUTANTS = [
    ("tlast one word early", "(idx + 1 == NUM_WORDS - 1)", "(idx + 1 == NUM_WORDS - 2)"),
    ("advance without tready", "end else if (beat) begin", "end else if (m_tvalid) begin"),
    ("tvalid waits for tready", "if (start) begin", "if (start && m_tready) begin"),
    ("next word index wrong", "data_flat[(idx + 1) * 32 +: 32]", "data_flat[idx * 32 +: 32]"),
    ("busy low on last word", "assign busy = m_tvalid;", "assign busy = m_tvalid && !m_tlast;"),
    ("start restarts a packet", "end else if (beat) begin",
     "end else if (start) begin\n            idx <= {IW{1'b0}};  m_tdata <= data_flat[0 +: 32];\n        end else if (beat) begin"),
]


def run(rtl, n, out):
    vvp = Path(out) / "rs.vvp"
    subprocess.run(["iverilog", "-g2012", "-s", "result_streamer_tb", "-P",
                    "result_streamer_tb.NUM_WORDS={}".format(n), "-o", str(vvp),
                    str(rtl), str(TB)], check=True)
    return subprocess.run(["vvp", "-n", str(vvp)], text=True,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT).stdout


def main():
    fails = 0
    src = RTL.read_text()
    with tempfile.TemporaryDirectory() as out:
        for n in SIZES:
            log = run(RTL, n, out)
            ok = PASS_LINE in log
            line = [x for x in log.splitlines() if "RESULT STREAMER TESTS" in x]
            print("{} streamer NUM_WORDS={:<3} | {}".format("PASS" if ok else "FAIL", n,
                                                           line[0] if line else "no result line"))
            if not ok:
                fails += 1
                print(log)
        for name, old, new in MUTANTS:
            if src.count(old) != 1:
                print("FAIL mutant '{}': pattern not found once in the RTL".format(name))
                fails += 1
                continue
            m = Path(out) / "result_streamer_mut.v"
            m.write_text(src.replace(old, new))
            caught = PASS_LINE not in run(m, 16, out)
            print("{} mutant  {}".format("CAUGHT " if caught else "MISSED ", name))
            if not caught:
                fails += 1
    total = len(SIZES) + len(MUTANTS)
    if fails:
        print("{} of {} checks FAILED".format(fails, total))
        return 1
    print("ALL {} RESULT STREAMER REGRESSION CHECKS PASSED ({} sizes, {} mutants caught)".format(
        total, len(SIZES), len(MUTANTS)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
