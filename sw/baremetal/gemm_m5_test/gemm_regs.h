/*
 * gemm_regs.h - register map for gemm_accel_axi_top (unified top, M4/M5)
 *               and the AXI DMA in Direct Register mode (M5)
 *
 * Derived from rtl/axi/gemm_accel_axi_top.v. Offsets 0x000-0x00C, 0x100,
 * 0x140 and 0x200 are identical to os_gemm_axi_lite_top (Stage 13), so this
 * header also works with the M2 bitstream if the new registers are not used.
 * Base addresses are fixed by the build scripts (create_m2_gp.tcl to create_m5_dma.tcl).
 *
 * COMMAND is VALUE-ENCODED, not bit flags: the RTL accepts 0, 1, 2, 4, 8 and
 * 16, each only in the right state; anything else returns SLVERR.
 */
#ifndef GEMM_REGS_H
#define GEMM_REGS_H

#include <stdint.h>
#include "xil_io.h"

/* Set in the block design by the build scripts (0x43C0_0000, 4 KB). A wrong
 * address can hang the A9 on a bus access, so change it only together with
 * the Tcl script. Override with -DGEMM_BASEADDR=... if needed. */
#ifndef GEMM_BASEADDR
#define GEMM_BASEADDR 0x43C00000u
#endif

/* BRAM window for SRC_SEL = 2 (create_m4b_bram.tcl): AXI BRAM Controller at
 * 0x4000_0000, 4 KB. Packed word w goes at GEMM_BRAM_BASEADDR + 4*w; the
 * bram_stream_reader always starts at word 0. */
#ifndef GEMM_BRAM_BASEADDR
#define GEMM_BRAM_BASEADDR 0x40000000u
#endif

/* Must match the bitstream; the test checks CONFIG at start-up.
 * Override per build, e.g. -DGEMM_K=64 in UserConfig.cmake compile definitions. */
#ifndef GEMM_M
#define GEMM_M 4   /* RTL: ROWS */
#endif
#ifndef GEMM_K
#define GEMM_K 4   /* RTL: K    */
#endif
#ifndef GEMM_N
#define GEMM_N 4   /* RTL: COLS */
#endif

/* ---- Register offsets (byte addresses, 12-bit AXI address space) ---- */
#define GEMM_REG_COMMAND      0x000u  /* write-only: see COMMAND values below              */
#define GEMM_REG_STATUS       0x004u  /* read-only                                          */
#define GEMM_REG_LOAD_INDEX   0x008u  /* r/w, must be < K                                   */
#define GEMM_REG_CONFIG       0x00Cu  /* read-only: {8'd0, K, COLS, ROWS}                   */
#define GEMM_REG_SRC_SEL      0x010u  /* r/w: 0 legacy, 1 GP push, 2 AXI-Stream; idle only  */
#define GEMM_REG_LOAD_DATA    0x014u  /* write-only: packed word, SRC_SEL=1 and armed       */
#define GEMM_REG_CYCLES       0x018u  /* read-only: PL clocks START pulse -> DONE pulse     */
#define GEMM_REG_LOAD_CYCLES  0x01Cu  /* read-only: PL clocks STREAM_ARM -> loader done    */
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
#define GEMM_CMD_STREAM_ARM   8u  /* SRC_SEL 1 or 2: start a packed load (loader);
                                     clears sticky DONE                                  */
#define GEMM_CMD_RESULT_STREAM 16u /* after DONE, no packet in flight: send the results
                                     on m_axis (RESULT register order, tlast on the last).
                                     Issue it before the next STREAM_ARM / LOAD_BEGIN.   */

/* ---- SRC_SEL values ---- */
#define GEMM_SRC_LEGACY       0u
#define GEMM_SRC_GP           1u
#define GEMM_SRC_STREAM       2u

/* Packed load: K groups of ceil((M+N)/2) words. Group k holds column k of A
 * then row k of B, two int16 per word, the earlier value in bits [15:0]. */
#define GEMM_WORDS_PER_K      ((GEMM_M + GEMM_N + 1) / 2)
#define GEMM_TOTAL_WORDS      (GEMM_K * GEMM_WORDS_PER_K)
_Static_assert(GEMM_TOTAL_WORDS * 4 <= 4096, "packed operands exceed the 4 KB BRAM window");
_Static_assert(GEMM_M <= 16 && GEMM_N <= 16 && GEMM_K <= 255, "outside the RTL's supported sizes");

/* ---- STATUS bits (from the read mux in the RTL) ---- */
#define GEMM_STAT_LOAD_READY   (1u << 0)
#define GEMM_STAT_START_READY  (1u << 1)
#define GEMM_STAT_BUSY         (1u << 2)
#define GEMM_STAT_DONE_STICKY  (1u << 3)  /* done_sticky || done pulse */
#define GEMM_STAT_DONE_PULSE   (1u << 4)  /* raw one-cycle done        */
#define GEMM_STAT_STAGED_ALL   (1u << 5)  /* every A and B stage reg written since last commit */
#define GEMM_STAT_LOADER_BUSY  (1u << 6)  /* packed load in progress                          */
#define GEMM_STAT_LOADER_ERR   (1u << 7)  /* tlast misplaced; held until next STREAM_ARM      */
#define GEMM_STAT_RESULT_BUSY  (1u << 8)  /* result packet in flight on m_axis                */

/* ---- AXI DMA, Direct Register mode (PG021), M5 build (create_m5_dma.tcl) ----
 * MM2S reads packed operands from DDR into gemm0/s_axis; S2MM writes the
 * result packet from gemm0/m_axis into DDR. Both masters use the ACP with
 * AxUSER tied to 31 (coherent), so no cache flush or invalidate is needed. */
#ifndef GEMM_DMA_BASEADDR
#define GEMM_DMA_BASEADDR 0x40400000u
#endif
#define DMA_MM2S_DMACR   0x00u
#define DMA_MM2S_DMASR   0x04u
#define DMA_MM2S_SA      0x18u
#define DMA_MM2S_LENGTH  0x28u   /* writing it starts the transfer */
#define DMA_S2MM_DMACR   0x30u
#define DMA_S2MM_DMASR   0x34u
#define DMA_S2MM_DA      0x48u
#define DMA_S2MM_LENGTH  0x58u   /* buffer size; the transfer ends at tlast */
#define DMA_CR_RS        (1u << 0)   /* run / stop      */
#define DMA_CR_RESET     (1u << 2)   /* soft reset      */
#define DMA_SR_HALTED    (1u << 0)
#define DMA_SR_IDLE      (1u << 1)
#define DMA_SR_ERR_MASK  (0x7u << 4) /* DMAIntErr, DMASlvErr, DMADecErr */
#define DMA_SR_IOC       (1u << 12)  /* transfer complete; write 1 to clear */

/* ---- CONFIG decode ---- */
#define GEMM_CFG_ROWS(v)  ((v) & 0xFFu)
#define GEMM_CFG_COLS(v)  (((v) >> 8)  & 0xFFu)
#define GEMM_CFG_K(v)     (((v) >> 16) & 0xFFu)

/* ---- Accessors ---- */
static inline void     gemm_wr(uint32_t off, uint32_t v) { Xil_Out32(GEMM_BASEADDR + off, v); }
static inline uint32_t gemm_rd(uint32_t off)             { return Xil_In32(GEMM_BASEADDR + off); }
static inline void     dma_wr(uint32_t off, uint32_t v)  { Xil_Out32(GEMM_DMA_BASEADDR + off, v); }
static inline uint32_t dma_rd(uint32_t off)              { return Xil_In32(GEMM_DMA_BASEADDR + off); }

#endif /* GEMM_REGS_H */
