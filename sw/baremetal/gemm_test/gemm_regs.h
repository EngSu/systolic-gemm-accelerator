/*
 * gemm_regs.h - register map for os_gemm_axi_lite_top (Stage 13 RTL)
 *
 * Derived from rtl/axi/os_gemm_axi_lite_top.v.
 * Base address is fixed by fpga/zedboard/scripts/create_m2_gp.tcl.
 *
 * COMMAND is VALUE-ENCODED, not bit flags: the RTL accepts only 0, 1, 2, 4
 * (and only in the right state); anything else returns SLVERR.
 */
#ifndef GEMM_REGS_H
#define GEMM_REGS_H

#include <stdint.h>
#include "xil_io.h"

/* Set in the block design by create_m2_gp.tcl (0x43C0_0000, 4 KB). A wrong
 * address can hang the A9 on a bus access, so change it only together with
 * the Tcl script. Override with -DGEMM_BASEADDR=... if needed. */
#ifndef GEMM_BASEADDR
#define GEMM_BASEADDR 0x43C00000u
#endif

/* Must match the synthesized IP (checked against CONFIG at startup). */
#define GEMM_M 4   /* RTL: ROWS */
#define GEMM_K 4   /* RTL: K    */
#define GEMM_N 4   /* RTL: COLS */

/* ---- Register offsets (byte addresses, 12-bit AXI address space) ---- */
#define GEMM_REG_COMMAND      0x000u  /* write-only: 0 nop, 1 START, 2 LOAD_BEGIN, 4 COMMIT */
#define GEMM_REG_STATUS       0x004u  /* read-only                                          */
#define GEMM_REG_LOAD_INDEX   0x008u  /* r/w, must be < K                                   */
#define GEMM_REG_CONFIG       0x00Cu  /* read-only: {8'd0, K, COLS, ROWS}                   */
#define GEMM_REG_A_STAGE(r)   (0x100u + 4u * (uint32_t)(r))   /* low 16 bits used */
#define GEMM_REG_B_STAGE(c)   (0x140u + 4u * (uint32_t)(c))   /* low 16 bits used */
#define GEMM_REG_RESULT(r,c)  (0x200u + 4u * (uint32_t)((r) * GEMM_N + (c)))

/* ---- COMMAND values ---- */
#define GEMM_CMD_NOP          0u
#define GEMM_CMD_START        1u  /* accepted only when START_READY; clears sticky DONE  */
#define GEMM_CMD_LOAD_BEGIN   2u  /* accepted only when LOAD_READY; clears loaded flags
                                     and sticky DONE                                     */
#define GEMM_CMD_COMMIT       4u  /* needs LOAD_READY, all A/B stage regs written since
                                     last commit, and LOAD_INDEX < K                     */

/* ---- STATUS bits (from the read mux in the RTL) ---- */
#define GEMM_STAT_LOAD_READY   (1u << 0)
#define GEMM_STAT_START_READY  (1u << 1)
#define GEMM_STAT_BUSY         (1u << 2)
#define GEMM_STAT_DONE_STICKY  (1u << 3)  /* done_sticky || done pulse */
#define GEMM_STAT_DONE_PULSE   (1u << 4)  /* raw one-cycle done        */
#define GEMM_STAT_STAGED_ALL   (1u << 5)  /* every A and B stage reg written since last commit */

/* ---- CONFIG decode ---- */
#define GEMM_CFG_ROWS(v)  ((v) & 0xFFu)
#define GEMM_CFG_COLS(v)  (((v) >> 8)  & 0xFFu)
#define GEMM_CFG_K(v)     (((v) >> 16) & 0xFFu)

/* ---- Accessors ---- */
static inline void     gemm_wr(uint32_t off, uint32_t v) { Xil_Out32(GEMM_BASEADDR + off, v); }
static inline uint32_t gemm_rd(uint32_t off)             { return Xil_In32(GEMM_BASEADDR + off); }

#endif /* GEMM_REGS_H */
