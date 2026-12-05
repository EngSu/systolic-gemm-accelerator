/*******************************************************************************
 * Author:   Sumaia A
 * Project:  systolic-gemm-accelerator
 * File:     sw/baremetal/hello_timer/hello_timer.c
 * Purpose:  Milestone 1. Proves UART output works and validates the timing
 *           method every later measurement will use: the Cortex-A9 global
 *           timer, read with XTime_GetTime().
 * Platform: Vitis 2025.2, standalone BSP, ps7_cortexa9_0.
 *           In the SDT flow (Vitis 2023.2 and later) XTime, XTime_GetTime and
 *           COUNTS_PER_SECOND come from the xiltimer library (xiltimer.h);
 *           in the older flow they come from xtime_l.h. Both read the A9
 *           global timer, which counts at half the CPU clock.
 * Status:   Run on the ZedBoard 5 Dec 2026 (650 MHz CPU, 325 MHz timer).
 ******************************************************************************/
#include <stdio.h>
#include "xil_printf.h"
#ifdef SDT
#include "xiltimer.h"  /* XTime, XTime_GetTime, COUNTS_PER_SECOND */
#else
#include "xtime_l.h"
#endif
#include "sleep.h"     /* usleep */

/* xiltimer defines COUNTS_PER_SECOND as XPAR_CPU_CORE_CLOCK_FREQ_HZ/2 with no
   parentheses, so "x / (double)COUNTS_PER_SECOND" divides by 2 twice (a 4x
   error, seen on the board on 5 Dec 2026). Always use it through TIMER_HZ. */
#define TIMER_HZ ((double)(COUNTS_PER_SECOND))

static double ticks_to_us(XTime ticks)
{
    return (double)ticks * 1.0e6 / TIMER_HZ;
}

int main(void)
{
    XTime t0, t1, overhead_min = (XTime)-1;

    /* xiltimer starts the global timer on the first sleep call, so make one
       short call before any measurement. */
    usleep(1);

    xil_printf("\r\nsystolic-gemm-accelerator: milestone 1 (PS only)\r\n");
    printf("Global timer rate: %llu counts/s\r\n",
           (unsigned long long)(COUNTS_PER_SECOND));

    /* 1. Cost of reading the timer itself: back-to-back reads, keep the minimum. */
    for (int i = 0; i < 1000; i++) {
        XTime_GetTime(&t0);
        XTime_GetTime(&t1);
        if (t1 - t0 < overhead_min) overhead_min = t1 - t0;
    }
    printf("Timer read overhead (min of 1000): %llu ticks = %.3f us\r\n",
           (unsigned long long)overhead_min, ticks_to_us(overhead_min));

    /* 2. Sanity check against a known delay. Expect about 1,000,000 us. */
    XTime_GetTime(&t0);
    usleep(1000000);
    XTime_GetTime(&t1);
    printf("usleep(1 s) measured: %.1f us\r\n", ticks_to_us(t1 - t0));

    xil_printf("DONE\r\n");
    return 0;
}
