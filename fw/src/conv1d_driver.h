/* -----------------------------------------------------------------------------
 * conv1d_driver.h -- MMIO driver for the conv1d_accel (SoC address map)
 * Project : riscv-1dcnn-soc-sg13g2
 * -------------------------------------------------------------------------- */
#ifndef CONV1D_DRIVER_H
#define CONV1D_DRIVER_H

#include <stdint.h>

#define ACCEL_BASE      0x30000000u
#define UART_BASE       0x10000000u
#define TIMER_BASE      0x20000000u
#define BRAM_BASE       0x00000000u

/* conv1d_accel register offsets */
#define ACCEL_CTRL      0x00
#define ACCEL_STATUS    0x04
#define ACCEL_CFG       0x08
#define ACCEL_CYCLE     0x0C
#define ACCEL_IN        0x10
#define ACCEL_WEIGHT    0x14
#define ACCEL_OUT_ADDR  0x18
#define ACCEL_OUT_DATA  0x1C

#define ACCEL_START     0x1u
#define ACCEL_IRQ_EN    0x2u
#define ACCEL_SOFT_RST  0x4u
#define ACCEL_DONE      0x2u   /* STATUS bit1, write-1-to-clear */
#define ACCEL_BUSY      0x1u   /* STATUS bit0, read-only */

/* uart register offsets */
#define UART_DATA       0x00
#define UART_STATUS     0x04
#define UART_CLKDIV     0x08

/* timer register offsets */
#define TIMER_CTRL      0x00
#define TIMER_VALUE     0x04

static inline volatile uint32_t *reg32(uint32_t base, uint32_t off)
{
    return (volatile uint32_t *)(base + off);
}

static inline void accel_set_cfg(uint32_t in_len, uint32_t k)
{
    *reg32(ACCEL_BASE, ACCEL_CFG) = ((k & 0xFu) << 8) | (in_len & 0xFFu);
}

static inline void accel_start(void)
{
    *reg32(ACCEL_BASE, ACCEL_CTRL) = ACCEL_START;
}

static inline uint32_t accel_status(void)
{
    return *reg32(ACCEL_BASE, ACCEL_STATUS);
}

static inline void accel_clear_done(void)
{
    *reg32(ACCEL_BASE, ACCEL_STATUS) = ACCEL_DONE;
}

static inline uint32_t accel_cycles(void)
{
    return *reg32(ACCEL_BASE, ACCEL_CYCLE);
}

static inline void accel_put_input(int16_t v)
{
    *reg32(ACCEL_BASE, ACCEL_IN) = (uint32_t)(uint16_t)v;
}

static inline void accel_put_weight(int16_t v)
{
    *reg32(ACCEL_BASE, ACCEL_WEIGHT) = (uint32_t)(uint16_t)v;
}

static inline void accel_read_out(uint32_t idx, int16_t *out)
{
    *reg32(ACCEL_BASE, ACCEL_OUT_ADDR) = idx;
    out[idx] = (int16_t)*reg32(ACCEL_BASE, ACCEL_OUT_DATA);
}

/* Blocking start-and-wait helper: programs CFG, weights, inputs, starts,
 * polls STATUS.done, returns hardware cycle count. Weight/input arrays use
 * the same orders as the MMIO ports (weights tap-major w[k*4+c]). */
uint32_t accel_run(const int16_t *input, uint32_t n, const int16_t *weights,
                   uint32_t k, int16_t *out_flat);

/* timer helpers */
static inline uint32_t timer_read(void)
{
    return *reg32(TIMER_BASE, TIMER_VALUE);
}

#endif /* CONV1D_DRIVER_H */
