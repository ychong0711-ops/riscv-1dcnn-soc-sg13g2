/* -----------------------------------------------------------------------------
 * conv1d_driver.c -- conv1d_accel MMIO driver implementation
 * Project : riscv-1dcnn-soc-sg13g2
 * -------------------------------------------------------------------------- */
#include "conv1d_driver.h"

uint32_t accel_run(const int16_t *input, uint32_t n, const int16_t *weights,
                   uint32_t k, int16_t *out_flat)
{
    uint32_t i;
    accel_set_cfg(n, k);
    /* weights in tap-major order: for k in 0..K-1: for c in 0..3 */
    for (i = 0; i < k * 4u; i++)
        accel_put_weight(weights[i]);
    for (i = 0; i < n; i++)
        accel_put_input(input[i]);
    accel_start();
    while (!(accel_status() & ACCEL_DONE))
        ;
    i = (n - k + 1u) * 4u;
    while (i--)
        accel_read_out(i, out_flat);
    return accel_cycles();
}
