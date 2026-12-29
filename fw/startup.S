# -----------------------------------------------------------------------------
# startup.S -- bare-metal entry point for PicoRV32 SoC
# Project : riscv-1dcnn-soc-sg13g2
#
# Reset vector is 0x00000000 (BRAM base). C runtime needs no libc:
#  - initialise gp (__global_pointer$) before any relaxed global access
#  - set stack pointer to _stack_top (top of the 64 KB BRAM)
#  - zero .bss
#  - jump to main()
# -----------------------------------------------------------------------------
    .section .text.start, "ax", @progbits
    .globl  _start
_start:
    # Linker relaxation rewrites global accesses (e.g. __bss_end) into
    # gp-relative form, so gp must be set up before the first global use.
    .option push
    .option norelax
    la      gp, __global_pointer$
    .option pop
    la      sp, _stack_top

    # zero .bss
    la      t0, __bss_start
    la      t1, __bss_end
1:  bgeu    t0, t1, 2f
    sw      zero, 0(t0)
    addi    t0, t0, 4
    j       1b
2:
    call    main
3:  j       3b                      # hang if main returns

    .size _start, . - _start
