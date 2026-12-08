/*******************************************************************************
 * Author:   Sumaia A
 * Project:  systolic-gemm-accelerator
 * File:     sw/baremetal/gemm_m4b_test/gemm_m4b_test.c
 * Purpose:  Milestone 4b. On the BRAM build (create_m4b_bram.tcl), measure on
 *           one bitstream and the same data:
 *             GP push        - STREAM_ARM + 16 packed LOAD_DATA writes
 *             BRAM           - 16 packed writes into the BRAM window, then
 *                              STREAM_ARM; the reader streams them in
 *             BRAM resident  - operands already in the BRAM: STREAM_ARM only
 *                              (the reuse case; not a full load)
 *           plus CYCLES / LOAD_CYCLES and the ARM software baseline.
 * Platform: Vitis 2025.2, standalone (SDT), ps7_cortexa9_0, built at -O2.
 *           The BRAM window is device memory in the standalone translation
 *           table, so writes are not cached and no cache flush is needed.
 * Status:   Compiled with a host stub only; not yet run on the board.
 *
 * Timing method (same as M2): A9 global timer (325 MHz), 1 warm-up, REPS timed
 * runs on the same data, min / median / max; every timed result is checked.
 * In-fabric counters are 100 MHz PL clocks (10 ns each).
 * No SLVERR is provoked in normal flow: an SLVERR on a CPU write becomes an
 * external abort, so the code checks STATUS before START.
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
#include "xil_exception.h"

/* ---- abort trace: where was the program when a data abort hit? ----
 * A bus error (SLVERR/DECERR) on a GP0 or BRAM access becomes a data abort
 * on the A9. The BSP's default handler spins silently; this one prints the
 * fault status (DFSR), fault address (DFAR) and the last step reached. */
static volatile const char *g_step = "init";
static volatile int g_case = -1, g_src = -1, g_word = -1;

static void abort_handler(void *cb)
{
    (void)cb;
    uint32_t dfsr, dfar;
    __asm__ volatile("mrc p15, 0, %0, c5, c0, 0" : "=r"(dfsr));
    __asm__ volatile("mrc p15, 0, %0, c6, c0, 0" : "=r"(dfar));
    xil_printf("\r\n*** DATA ABORT: DFSR=0x%x DFAR=0x%x\r\n", dfsr, dfar);
    xil_printf("*** step=%s case=%d src=%d word=%d\r\n", g_step, g_case, g_src, g_word);
    xil_printf("*** STATUS=0x%x SRC_SEL=0x%x LOAD_INDEX=%d LOAD_CYCLES=%d\r\n", gemm_rd(GEMM_REG_STATUS),
               gemm_rd(GEMM_REG_SRC_SEL), (int)gemm_rd(GEMM_REG_LOAD_INDEX), (int)gemm_rd(GEMM_REG_LOAD_CYCLES));
    for (;;) ;
}

#define TIMER_HZ    ((double)(COUNTS_PER_SECOND))   /* see hello_timer.c */
#define POLL_LIMIT  100000u
#define NUM_CASES   20
#define REPS        1000

static int16_t  A[GEMM_M][GEMM_K];
static int16_t  B[GEMM_K][GEMM_N];
static int32_t  C_hw[GEMM_M][GEMM_N], C_ref[GEMM_M][GEMM_N], C_sw[GEMM_M][GEMM_N];
static uint32_t packed[GEMM_TOTAL_WORDS];

static void sw_gemm(int32_t out[GEMM_M][GEMM_N])
{
    for (int r = 0; r < GEMM_M; r++)
        for (int c = 0; c < GEMM_N; c++) {
            uint32_t acc = 0;
            for (int k = 0; k < GEMM_K; k++)
                acc += (uint32_t)((int32_t)A[r][k] * (int32_t)B[k][c]);
            out[r][c] = (int32_t)acc;
        }
}

/* Pack A and B in the loader's order (rtl/loader/operand_loader.v). */
static void pack(void)
{
    for (int w = 0; w < GEMM_TOTAL_WORDS; w++) packed[w] = 0;
    for (int k = 0; k < GEMM_K; k++)
        for (int i = 0; i < GEMM_M + GEMM_N; i++) {
            uint16_t v = (uint16_t)((i < GEMM_M) ? A[i][k] : B[k][i - GEMM_M]);
            int w = k * GEMM_WORDS_PER_K + i / 2;
            packed[w] |= (i % 2) ? ((uint32_t)v << 16) : (uint32_t)v;
        }
}

static uint32_t lcg_state = 0xACE1u;
static int16_t rnd16(void) { lcg_state = lcg_state * 1664525u + 1013904223u; return (int16_t)(lcg_state >> 16); }

static void fill_case(int id)
{
    for (int r = 0; r < GEMM_M; r++)
        for (int q = 0; q < GEMM_K; q++) {
            int v = r * GEMM_K + q + 1;
            A[r][q] = (id == 0) ? (int16_t)v : (id == 1) ? (int16_t)((((r + q) % 2) == 0) ? -v : v)
                    : (id == 2) ? 32767 : (id == 3) ? -32768 : rnd16();
        }
    for (int q = 0; q < GEMM_K; q++)
        for (int c = 0; c < GEMM_N; c++) {
            int w = q * GEMM_N + c;
            B[q][c] = (id == 0) ? (int16_t)(5 + w) : (id == 1) ? (int16_t)((((q + c) % 2) == 0) ? (w + 2) : -(w + 2))
                    : (id == 2) ? 32767 : (id == 3) ? -32768 : rnd16();
        }
}

static int wait_status(uint32_t mask, uint32_t want)
{
    for (uint32_t i = 0; i < POLL_LIMIT; i++)
        if ((gemm_rd(GEMM_REG_STATUS) & mask) == want) return 0;
    return -1;
}

static int load_legacy(void)
{
    g_step = "load_legacy: wait LOAD_READY";
    if (wait_status(GEMM_STAT_LOAD_READY, GEMM_STAT_LOAD_READY)) return -1;
    g_step = "legacy LOAD_BEGIN";
    gemm_wr(GEMM_REG_COMMAND, GEMM_CMD_LOAD_BEGIN);
    for (int k = 0; k < GEMM_K; k++) {
        g_word = k;
        g_step = "legacy LOAD_INDEX";  gemm_wr(GEMM_REG_LOAD_INDEX, (uint32_t)k);
        g_step = "legacy A_STAGE";
        for (int r = 0; r < GEMM_M; r++) gemm_wr(GEMM_REG_A_STAGE(r), (uint32_t)(uint16_t)A[r][k]);
        g_step = "legacy B_STAGE";
        for (int c = 0; c < GEMM_N; c++) gemm_wr(GEMM_REG_B_STAGE(c), (uint32_t)(uint16_t)B[k][c]);
        g_step = "legacy COMMIT";      gemm_wr(GEMM_REG_COMMAND, GEMM_CMD_COMMIT);
    }
    return 0;
}

/* Packing is done before timing starts: software packs once, like a real
 * application that keeps its data in the packed format. */
static int load_gp(void)
{
    g_step = "load_gp";
    if (wait_status(GEMM_STAT_LOAD_READY, GEMM_STAT_LOAD_READY)) return -1;
    gemm_wr(GEMM_REG_COMMAND, GEMM_CMD_STREAM_ARM);
    for (int w = 0; w < GEMM_TOTAL_WORDS; w++) { g_word = w; gemm_wr(GEMM_REG_LOAD_DATA, packed[w]); }
    return 0;
}

static int load_bram(void)
{
    g_step = "load_bram";
    if (wait_status(GEMM_STAT_LOAD_READY, GEMM_STAT_LOAD_READY)) return -1;
    for (int w = 0; w < GEMM_TOTAL_WORDS; w++) {
        g_word = w;
        Xil_Out32(GEMM_BRAM_BASEADDR + 4u * (uint32_t)w, packed[w]);
    }
    g_step = "load_bram: STREAM_ARM";
    gemm_wr(GEMM_REG_COMMAND, GEMM_CMD_STREAM_ARM);
    return 0;
}

static int load_bram_resident(void)   /* operands already in the BRAM */
{
    g_step = "load_bram_resident";
    if (wait_status(GEMM_STAT_LOAD_READY, GEMM_STAT_LOAD_READY)) return -1;
    gemm_wr(GEMM_REG_COMMAND, GEMM_CMD_STREAM_ARM);
    return 0;
}

static int run(void)
{
    g_step = "run: wait START_READY";
    if (wait_status(GEMM_STAT_START_READY | GEMM_STAT_LOADER_BUSY, GEMM_STAT_START_READY)) return -2;
    g_step = "run: START";
    gemm_wr(GEMM_REG_COMMAND, GEMM_CMD_START);
    g_step = "run: wait DONE";
    return wait_status(GEMM_STAT_DONE_STICKY, GEMM_STAT_DONE_STICKY);
}

static void readback(void)
{
    g_step = "readback";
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
                if (print) xil_printf("  MISMATCH C[%d][%d] got=%d ref=%d\r\n", r, c, (int)got[r][c], (int)C_ref[r][c]);
                bad++;
            }
    return bad;
}

/* ---- statistics ---- */
typedef unsigned long long u64;
static u64 s_load[REPS], s_run[REPS], s_read[REPS], s_total[REPS], s_cyc[REPS], s_lcyc[REPS];

static int cmp_u64(const void *a, const void *b) { u64 x = *(const u64 *)a, y = *(const u64 *)b; return (x > y) - (x < y); }

static void report_ticks(const char *name, u64 *s)
{
    qsort(s, REPS, sizeof(u64), cmp_u64);
    double k = 1.0e9 / TIMER_HZ;
    printf("  %-24s min %9.1f ns  median %9.1f ns  max %9.1f ns\r\n", name, s[0] * k, s[REPS / 2] * k, s[REPS - 1] * k);
}

static void report_clocks(const char *name, u64 *s)
{
    qsort(s, REPS, sizeof(u64), cmp_u64);
    printf("  %-24s min %6llu clk   median %6llu clk   max %6llu clk  (x10 ns)\r\n", name, s[0], s[REPS / 2], s[REPS - 1]);
}

typedef int (*load_fn)(void);

static int measure(const char *label, uint32_t src, load_fn load, int with_lcyc)
{
    XTime t0, t1, t2, t3;
    int bad = 0;
    g_case = -2;  g_src = (int)src;  g_step = label;
    gemm_wr(GEMM_REG_SRC_SEL, src);
    if (load() || run()) { xil_printf("FAIL: warm-up (%s)\r\n", label); return 1; }
    readback();
    for (int i = 0; i < REPS; i++) {
        XTime_GetTime(&t0);
        int rc = load();
        XTime_GetTime(&t1);
        rc |= run();
        XTime_GetTime(&t2);
        readback();
        XTime_GetTime(&t3);
        if (rc || mismatches(C_hw, 0)) bad++;
        s_load[i] = t1 - t0;  s_run[i] = t2 - t1;  s_read[i] = t3 - t2;  s_total[i] = t3 - t0;
        s_cyc[i]  = gemm_rd(GEMM_REG_CYCLES);
        s_lcyc[i] = with_lcyc ? gemm_rd(GEMM_REG_LOAD_CYCLES) : 0;
    }
    printf("%s (SRC_SEL=%lu), %d runs:\r\n", label, (unsigned long)src, REPS);
    report_ticks("load", s_load);
    report_ticks("start -> DONE (polled)", s_run);
    report_ticks("readback (16 reads)", s_read);
    report_ticks("total", s_total);
    report_clocks("CYCLES (compute, PL)", s_cyc);
    if (with_lcyc) report_clocks("LOAD_CYCLES (PL)", s_lcyc);
    xil_printf("  wrong results: %d\r\n", bad);
    return bad;
}

int main(void)
{
    int fails = 0;
    Xil_ExceptionRegisterHandler(XIL_EXCEPTION_ID_DATA_ABORT_INT, (Xil_ExceptionHandler)abort_handler, NULL);
    __asm__ volatile("cpsie a" ::: "memory");   /* report refused (SLVERR) writes as aborts */
    usleep(1);
    xil_printf("\r\n=== GEMM %dx%dx%d, BRAM build: GP push vs BRAM ===\r\n", GEMM_M, GEMM_K, GEMM_N);
#if defined(__OPTIMIZE__)
    xil_printf("Built with optimisation on\r\n");
#else
    xil_printf("Built at -O0: set -O2 before quoting numbers\r\n");
#endif
    uint32_t cfg = gemm_rd(GEMM_REG_CONFIG);
    xil_printf("CONFIG: ROWS=%d COLS=%d K=%d, packed words=%d\r\n", (int)GEMM_CFG_ROWS(cfg),
               (int)GEMM_CFG_COLS(cfg), (int)GEMM_CFG_K(cfg), GEMM_TOTAL_WORDS);
    if (GEMM_CFG_ROWS(cfg) != GEMM_M || GEMM_CFG_COLS(cfg) != GEMM_N || GEMM_CFG_K(cfg) != GEMM_K) {
        xil_printf("FAIL: IP dimensions do not match gemm_regs.h\r\n");
        return 1;
    }
    if (gemm_rd(GEMM_REG_SRC_SEL) != 0) { xil_printf("FAIL: SRC_SEL not 0 after reset (wrong bitstream?)\r\n"); return 1; }
    /* The index register must hold K-1: catches a hardware index width that
     * does not match K (seen once: ADDR_WIDTH frozen at the K = 4 value). */
    gemm_wr(GEMM_REG_LOAD_INDEX, GEMM_K - 1);
    if (gemm_rd(GEMM_REG_LOAD_INDEX) != GEMM_K - 1) {
        xil_printf("FAIL: LOAD_INDEX reads %d after writing %d (index width wrong for K)\r\n",
                   (int)gemm_rd(GEMM_REG_LOAD_INDEX), GEMM_K - 1);
        return 1;
    }

    /* Correctness on both paths, alternating, no reset between cases. */
    int bad_cases = 0;
    for (int id = 0; id < NUM_CASES; id++) {
        fill_case(id);  sw_gemm(C_ref);  pack();
        for (uint32_t src = GEMM_SRC_LEGACY; src <= GEMM_SRC_STREAM; src++) {
            g_case = id;  g_src = (int)src;  g_word = -1;  g_step = "write SRC_SEL";
            gemm_wr(GEMM_REG_SRC_SEL, src);
            int rc = (src == GEMM_SRC_STREAM) ? load_bram() :
                     (src == GEMM_SRC_GP) ? load_gp() : load_legacy();
            int rr = run();
            if (rr) {
                xil_printf("case %d src %d: run() = %d (load rc %d), STATUS=0x%x LOAD_INDEX=%d LOAD_CYCLES=%d\r\n",
                           id, (int)src, rr, rc, (unsigned)gemm_rd(GEMM_REG_STATUS),
                           (int)gemm_rd(GEMM_REG_LOAD_INDEX), (int)gemm_rd(GEMM_REG_LOAD_CYCLES));
                bad_cases++;
                continue;
            }
            readback();
            if (rc || mismatches(C_hw, 1)) { xil_printf("case %d src %d: FAIL\r\n", id, (int)src); bad_cases++; }
        }
        if (gemm_rd(GEMM_REG_STATUS) & GEMM_STAT_LOADER_ERR) { xil_printf("case %d: LOADER_ERR set\r\n", id); bad_cases++; }
    }
    xil_printf("Correctness: %d of %d runs PASS (%d cases x 3 paths)\r\n", 3 * NUM_CASES - bad_cases, 3 * NUM_CASES, NUM_CASES);
    fails += bad_cases;

    /* Timing on the same random data. */
    fill_case(NUM_CASES);  sw_gemm(C_ref);  pack();
    fails += measure("GP push (packed LOAD_DATA)", GEMM_SRC_GP, load_gp, 1);
    fails += measure("BRAM (16 BRAM writes + stream)", GEMM_SRC_STREAM, load_bram, 1);
    fails += measure("BRAM, operands resident (arm only)", GEMM_SRC_STREAM, load_bram_resident, 1);
    gemm_wr(GEMM_REG_SRC_SEL, GEMM_SRC_LEGACY);

    XTime t0, t1;
    sw_gemm(C_sw);
    for (int i = 0; i < REPS; i++) { XTime_GetTime(&t0); sw_gemm(C_sw); XTime_GetTime(&t1); s_total[i] = t1 - t0; }
    if (mismatches(C_sw, 0)) fails++;
    printf("ARM software GEMM, %d runs:\r\n", REPS);
    report_ticks("total", s_total);

    xil_printf("=== %s ===\r\n", fails ? "FAIL" : "ALL PASS");
    return fails ? 1 : 0;
}
