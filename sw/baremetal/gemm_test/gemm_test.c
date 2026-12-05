/*******************************************************************************
 * Author:   Sumaia A
 * Project:  systolic-gemm-accelerator
 * File:     sw/baremetal/gemm_test/gemm_test.c
 * Purpose:  Milestone 2/3. Bare-metal correctness test and timing of the
 *           GP (AXI4-Lite register) variant of the accelerator, plus the
 *           ARM software baseline for the same GEMM.
 * Platform: Vitis 2025.2, standalone BSP (SDT flow), ps7_cortexa9_0,
 *           hardware build fpga/zedboard/scripts/create_m2_gp.tcl.
 * Status:   Compiled with a host stub only; not yet run on the board.
 *
 * Protocol (from rtl/axi/os_gemm_axi_lite_top.v):
 *   1. wait LOAD_READY; COMMAND = LOAD_BEGIN (2)
 *   2. for each k: LOAD_INDEX = k; write every A_STAGE[r] and B_STAGE[c];
 *      COMMAND = COMMIT (4)
 *   3. check START_READY; COMMAND = START (1)
 *   4. poll STATUS.DONE_STICKY (bounded)
 *   5. read RESULT[r][c]
 *
 * Timing method (shared by every variant):
 *   - A9 global timer via XTime_GetTime (325 MHz on this board, 3.08 ns/tick,
 *     about 43 ns per read). Always converted through TIMER_HZ.
 *   - One warm-up run, then REPS timed runs of the same data; report min and
 *     median in ns. The median is the headline number.
 *   - Each phase (load, start->DONE, readback) is timed separately, plus the
 *     total. Every timed run's result is checked against the reference.
 *   - The software baseline is timed the same way. Build the application with
 *     -O2 for the reported numbers; the program prints the level it was built at.
 ******************************************************************************/
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include "xil_printf.h"
#include "sleep.h"
#ifdef SDT
#include "xiltimer.h"
#else
#include "xtime_l.h"
#endif
#include "gemm_regs.h"

/* See hello_timer.c: COUNTS_PER_SECOND is an unparenthesised expression. */
#define TIMER_HZ ((double)(COUNTS_PER_SECOND))

#define POLL_LIMIT  100000u   /* status polls before declaring a timeout */
#define NUM_CASES   20        /* correctness cases: 4 patterns + 16 random */
#define REPS        1000      /* timed repetitions per measurement */

static int16_t A[GEMM_M][GEMM_K];
static int16_t B[GEMM_K][GEMM_N];
static int32_t C_hw[GEMM_M][GEMM_N];
static int32_t C_ref[GEMM_M][GEMM_N];
static int32_t C_sw[GEMM_M][GEMM_N];

/* ---------- reference / ARM baseline: int16 x int16 -> int32, wraps mod 2^32 ---------- */
static void sw_gemm(int32_t out[GEMM_M][GEMM_N])
{
    for (int r = 0; r < GEMM_M; r++)
        for (int c = 0; c < GEMM_N; c++) {
            uint32_t acc = 0;                     /* unsigned: defined wraparound */
            for (int k = 0; k < GEMM_K; k++)
                acc += (uint32_t)((int32_t)A[r][k] * (int32_t)B[k][c]);
            out[r][c] = (int32_t)acc;
        }
}

/* ---------- test vectors (cases 0..2 match tb/integration/os_axi4lite_gemm_tb.v) ---------- */
static uint32_t lcg_state = 0xACE1u;
static int16_t rnd16(void)
{
    lcg_state = lcg_state * 1664525u + 1013904223u;
    return (int16_t)(lcg_state >> 16);
}

static void fill_case(int id)
{
    for (int r = 0; r < GEMM_M; r++)
        for (int q = 0; q < GEMM_K; q++) {
            int v = r * GEMM_K + q + 1;
            switch (id) {
            case 0:  A[r][q] = (int16_t)v;                                break;
            case 1:  A[r][q] = (int16_t)((((r + q) % 2) == 0) ? -v : v);  break;
            case 2:  A[r][q] = 32767;                                     break;
            case 3:  A[r][q] = -32768;                                    break; /* C wraps to 0 at K=4 */
            default: A[r][q] = rnd16();                                   break;
            }
        }
    for (int q = 0; q < GEMM_K; q++)
        for (int c = 0; c < GEMM_N; c++) {
            int w = q * GEMM_N + c;
            switch (id) {
            case 0:  B[q][c] = (int16_t)(5 + w);                                     break;
            case 1:  B[q][c] = (int16_t)((((q + c) % 2) == 0) ? (w + 2) : -(w + 2)); break;
            case 2:  B[q][c] = 32767;                                                break;
            case 3:  B[q][c] = -32768;                                               break;
            default: B[q][c] = rnd16();                                              break;
            }
        }
}

/* ---------- hardware access ---------- */
static int wait_status(uint32_t mask, uint32_t want)
{
    for (uint32_t i = 0; i < POLL_LIMIT; i++)
        if ((gemm_rd(GEMM_REG_STATUS) & mask) == want)
            return 0;
    return -1;
}

static int hw_load(void)      /* 0 ok, -1 not LOAD_READY, -2 not START_READY after load */
{
    if (wait_status(GEMM_STAT_LOAD_READY, GEMM_STAT_LOAD_READY))
        return -1;
    gemm_wr(GEMM_REG_COMMAND, GEMM_CMD_LOAD_BEGIN);
    for (int k = 0; k < GEMM_K; k++) {
        gemm_wr(GEMM_REG_LOAD_INDEX, (uint32_t)k);
        for (int r = 0; r < GEMM_M; r++)
            gemm_wr(GEMM_REG_A_STAGE(r), (uint32_t)(uint16_t)A[r][k]);
        for (int c = 0; c < GEMM_N; c++)
            gemm_wr(GEMM_REG_B_STAGE(c), (uint32_t)(uint16_t)B[k][c]);
        gemm_wr(GEMM_REG_COMMAND, GEMM_CMD_COMMIT);
    }
    return (gemm_rd(GEMM_REG_STATUS) & GEMM_STAT_START_READY) ? 0 : -2;
}

static int hw_run(void)       /* 0 ok, -1 DONE timeout, -2 not START_READY */
{
    if (!(gemm_rd(GEMM_REG_STATUS) & GEMM_STAT_START_READY))
        return -2;
    gemm_wr(GEMM_REG_COMMAND, GEMM_CMD_START);
    return wait_status(GEMM_STAT_DONE_STICKY, GEMM_STAT_DONE_STICKY);
}

static void hw_read(void)
{
    for (int r = 0; r < GEMM_M; r++)
        for (int c = 0; c < GEMM_N; c++)
            C_hw[r][c] = (int32_t)gemm_rd(GEMM_REG_RESULT(r, c));
}

static int mismatches(int32_t got[GEMM_M][GEMM_N], int print)
{
    int bad = 0;
    for (int r = 0; r < GEMM_M; r++)
        for (int c = 0; c < GEMM_N; c++)
            if (got[r][c] != C_ref[r][c]) {
                if (print)
                    xil_printf("  MISMATCH C[%d][%d] got=%d ref=%d\r\n",
                               r, c, (int)got[r][c], (int)C_ref[r][c]);
                bad++;
            }
    return bad;
}

/* ---------- statistics ---------- */
static XTime s_load[REPS], s_run[REPS], s_read[REPS], s_total[REPS], s_sw[REPS];

static int cmp_xtime(const void *a, const void *b)
{
    XTime x = *(const XTime *)a, y = *(const XTime *)b;
    return (x > y) - (x < y);
}

static void report(const char *name, XTime *s, int n)
{
    qsort(s, (size_t)n, sizeof(XTime), cmp_xtime);
    double ns_per_tick = 1.0e9 / TIMER_HZ;
    printf("  %-22s min %9.1f ns   median %9.1f ns   max %9.1f ns\r\n",
           name, (double)s[0] * ns_per_tick, (double)s[n / 2] * ns_per_tick,
           (double)s[n - 1] * ns_per_tick);
}

int main(void)
{
    int fails = 0;
    XTime t0, t1, t2, t3;

    usleep(1);   /* starts the global timer (xiltimer) */

    xil_printf("\r\n=== GEMM %dx%dx%d, GP variant (AXI4-Lite registers) ===\r\n",
               GEMM_M, GEMM_K, GEMM_N);
#if defined(__OPTIMIZE__)
    xil_printf("Built with optimisation on%s\r\n",
#  if defined(__OPTIMIZE_SIZE__)
               " (-Os)");
#  else
               "");
#  endif
#else
    xil_printf("Built at -O0: set -O2 before quoting the software baseline\r\n");
#endif
    printf("Timer: %.0f Hz\r\n", TIMER_HZ);

    uint32_t cfg = gemm_rd(GEMM_REG_CONFIG);
    xil_printf("CONFIG: ROWS=%d COLS=%d K=%d\r\n",
               (int)GEMM_CFG_ROWS(cfg), (int)GEMM_CFG_COLS(cfg), (int)GEMM_CFG_K(cfg));
    if (GEMM_CFG_ROWS(cfg) != GEMM_M || GEMM_CFG_COLS(cfg) != GEMM_N ||
        GEMM_CFG_K(cfg) != GEMM_K) {
        xil_printf("FAIL: IP dimensions do not match gemm_regs.h\r\n");
        return 1;
    }

    /* 1. Correctness: cases back to back, no reset between them. */
    for (int id = 0; id < NUM_CASES; id++) {
        fill_case(id);
        sw_gemm(C_ref);
        int rc_load = hw_load();
        int rc_run  = (rc_load == 0) ? hw_run() : -9;
        if (rc_load || rc_run) {
            xil_printf("case %d: FAIL (load rc=%d, run rc=%d)\r\n", id, rc_load, rc_run);
            fails++;
            continue;
        }
        hw_read();
        int bad = mismatches(C_hw, 1);
        if (bad) { xil_printf("case %d: FAIL\r\n", id); fails++; }
    }
    xil_printf("Correctness: %d of %d cases PASS\r\n", NUM_CASES - fails, NUM_CASES);

    /* 2. Timing: same random data, one warm-up, then REPS timed runs. */
    fill_case(NUM_CASES);
    sw_gemm(C_ref);
    if (hw_load() || hw_run()) { xil_printf("FAIL: warm-up run\r\n"); return 1; }
    hw_read();

    int timed_fail = 0;
    for (int i = 0; i < REPS; i++) {
        XTime_GetTime(&t0);
        int rc = hw_load();
        XTime_GetTime(&t1);
        rc |= hw_run();
        XTime_GetTime(&t2);
        hw_read();
        XTime_GetTime(&t3);
        if (rc || mismatches(C_hw, 0)) timed_fail++;
        s_load[i] = t1 - t0;  s_run[i] = t2 - t1;  s_read[i] = t3 - t2;  s_total[i] = t3 - t0;
    }

    /* 3. ARM software baseline: same data, same method. */
    sw_gemm(C_sw);                                    /* warm-up */
    for (int i = 0; i < REPS; i++) {
        XTime_GetTime(&t0);
        sw_gemm(C_sw);
        XTime_GetTime(&t1);
        s_sw[i] = t1 - t0;
    }
    if (mismatches(C_sw, 0)) timed_fail++;

    printf("Timing over %d runs (timer read cost ~43 ns is included):\r\n", REPS);
    report("GP load (41 writes)", s_load, REPS);
    report("GP start -> DONE", s_run, REPS);
    report("GP readback (16 reads)", s_read, REPS);
    report("GP total", s_total, REPS);
    report("ARM software GEMM", s_sw, REPS);
    xil_printf("Timed runs with wrong results: %d\r\n", timed_fail);

    fails += timed_fail ? 1 : 0;
    xil_printf("=== %s ===\r\n", fails ? "FAIL" : "ALL PASS");
    return fails ? 1 : 0;
}
