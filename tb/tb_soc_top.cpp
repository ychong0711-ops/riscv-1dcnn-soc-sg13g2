// -----------------------------------------------------------------------------
// tb_soc_top.cpp -- Verilator C++ co-simulation of the full SoC
// Project : riscv-1dcnn-soc-sg13g2
//
// Runs the compiled firmware (build/firmware.hex via $readmemh in the BRAM)
// on the PicoRV32 SoC, decodes the UART TX pin (software UART decoder) and
// prints the firmware log to stdout. Exits when the firmware prints the
// "### DONE ###" sentinel or the cycle budget is exhausted.
//
// Build (see root Makefile / ci.yml):
//   verilator --cc rtl/soc_top.sv rtl/bus/*.sv rtl/peripherals/*.sv \
//             rtl/accel/*.sv rtl/core/picorv32.v --top-module soc_top \
//             --exe tb/tb_soc_top.cpp -o vsoc --Mdir build/soc \
//             -GUART_CLK_DIV=8 -CFLAGS "-O2 -DUART_BIT_CYCLES=8"
// -----------------------------------------------------------------------------
#include <cstdio>
#include "Vsoc_top.h"
#include "verilated.h"
#if defined(CPU_DEBUG) || defined(UART_DBG)
#include "Vsoc_top___024root.h"
#endif
#if VM_TRACE
#include "verilated_vcd_c.h"
static VerilatedVcdC *g_tfp = nullptr;
#endif
static vluint64_t g_time = 0;

static void eval_half(Vsoc_top *t, int clk_val)
{
    t->clk = clk_val;
    t->eval();
#if VM_TRACE
    if (g_tfp)
        g_tfp->dump(g_time);
#endif
    g_time++;
}

#ifndef UART_BIT_CYCLES
#define UART_BIT_CYCLES 8        // must match -GUART_CLK_DIV at build time
#endif

static const char kSentinel[] = "### DONE ###";

int main(int argc, char **argv)
{
    Verilated::commandArgs(argc, argv);
    Verilated::traceEverOn(true);
    Vsoc_top *top = new Vsoc_top;
    top->clk = 0;
    top->resetn = 0;
    top->uart_rxd = 1;

    for (int i = 0; i < 10; i++) {          // reset for 10 cycles
        top->clk = 0; top->eval();
        top->clk = 1; top->eval();
    }
    top->resetn = 1;
#if VM_TRACE
    g_tfp = new VerilatedVcdC;
    top->trace(g_tfp, 99);
    g_tfp->open("dump.vcd");
#endif
#if defined(CPU_DEBUG) || defined(UART_DBG)
    auto *rootp = top->rootp;
#endif

#ifdef SIM_MAX_CYCLES
    const long kMaxCycles = SIM_MAX_CYCLES;
#else
    const long kMaxCycles = 80000000;
#endif
    vluint64_t cyc = 0;

    // software UART decoder state (8N1, LSB first)
    int bit_idx = -1;                       // -1 = hunting for start bit
    long cyc_in_bit = 0;
    unsigned rx_byte = 0;
    int prev_txd = 1;
    int sent_len = 0;
    bool stop = false;

    while (cyc < kMaxCycles && !stop) {
        eval_half(top, 0);
        eval_half(top, 1);
        cyc++;
#ifdef UART_DBG
        static int prev_txd_dbg = 1;
        static long quiet = 0;
        static int last_rout = 0;
        if (top->uart_txd != prev_txd_dbg) {
            printf("[cyc %llu] uart_txd -> %d\n", (unsigned long long)cyc,
                   top->uart_txd);
            prev_txd_dbg = top->uart_txd;
        }
        {
            int rout = (rootp->soc_top__DOT__cpu_awvalid << 14) |
                       (rootp->soc_top__DOT__cpu_wvalid << 13) |
                       (rootp->soc_top__DOT__cpu_arvalid << 12) |
                       (rootp->soc_top__DOT__cpu_bvalid << 11) |
                       (rootp->soc_top__DOT__cpu_rvalid << 10) |
                       ((rootp->soc_top__DOT__u_xbar__DOT__aw_go) << 9) |
                       ((rootp->soc_top__DOT__u_xbar__DOT__ar_go) << 8) |
                       ((rootp->soc_top__DOT__s_awvalid & 0xF) << 4) |
                       (rootp->soc_top__DOT__s_arvalid & 0xF);
            if (rout != last_rout) {
                printf("[cyc %6llu] awv=%d wv=%d arv=%d bv=%d rv=%d awgo=%d argo=%d s_awv=%x s_arv=%x aw=%08x ar=%08x\n",
                       (unsigned long long)cyc,
                       (rout>>14)&1, (rout>>13)&1, (rout>>12)&1,
                       (rout>>11)&1, (rout>>10)&1, (rout>>9)&1, (rout>>8)&1,
                       (rout>>4)&0xF, rout&0xF,
                       rootp->soc_top__DOT__cpu_awaddr,
                       rootp->soc_top__DOT__cpu_araddr);
                last_rout = rout;
            }
        }
        if (++quiet >= 100000) {
            printf("[cyc %5llu] ... quiet (pc=%08x)\n",
                   (unsigned long long)cyc,
                   rootp->soc_top__DOT__u_cpu__DOT__picorv32_core__DOT__reg_pc);
            quiet = 0;
        }
#endif
#ifdef CPU_DEBUG
        if (cyc < 200 || (cyc % 100) == 0)
            printf("[cyc %5llu] pc=%08x st=%d memv=%d memr=%d arv=%d arr=%d rv=%d rdata=%08x bram_arr=%d\n",
                   (unsigned long long)cyc,
                   rootp->soc_top__DOT__u_cpu__DOT__picorv32_core__DOT__reg_pc,
                   rootp->soc_top__DOT__u_cpu__DOT__picorv32_core__DOT__cpu_state,
                   rootp->soc_top__DOT__u_cpu__DOT__mem_valid,
                   rootp->soc_top__DOT__u_cpu__DOT__mem_ready,
                   rootp->soc_top__DOT__cpu_arvalid,
                   rootp->soc_top__DOT__cpu_arready,
                   rootp->soc_top__DOT__cpu_rvalid,
                   rootp->soc_top__DOT__cpu_rdata,
                   rootp->soc_top__DOT__s_arready & 0x1);
#endif

        int txd = top->uart_txd;

        if (bit_idx < 0) {
            if (prev_txd == 1 && txd == 0) {    // start bit falling edge
                bit_idx = 0;
                cyc_in_bit = 0;
                rx_byte = 0;
            }
        } else {
            cyc_in_bit++;
            // sample centre of data bit i at (1.5 + i) bit periods
            long sample_at = UART_BIT_CYCLES * (bit_idx + 1) +
                             UART_BIT_CYCLES / 2;
            if (cyc_in_bit == sample_at) {
                rx_byte |= (unsigned)(txd & 1) << bit_idx;
                bit_idx++;
                if (bit_idx == 8) {
                    char c = (char)rx_byte;
                    fputc(c, stdout);
                    fflush(stdout);
                    // sentinel tracking
                    if (c == kSentinel[sent_len]) {
                        sent_len++;
                        if (sent_len == (int)sizeof(kSentinel) - 1) {
                            // drain a few cycles for the trailing CRLF
                            for (int i = 0; i < 300; i++) {
                                eval_half(top, 0);
                                eval_half(top, 1);
                                cyc++;
                            }
                            stop = true;
                        }
                    } else {
                        sent_len = (c == kSentinel[0]) ? 1 : 0;
                    }
                    bit_idx = -1;               // back to hunting (stop bit)
                }
            }
        }
        prev_txd = txd;
    }

    printf("\n[sim] total cycles: %llu\n", (unsigned long long)cyc);
#if VM_TRACE
    if (g_tfp) {
        g_tfp->close();
        delete g_tfp;
    }
#endif
    top->final();
    delete top;
    return stop ? 0 : 1;
}
