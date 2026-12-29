# -----------------------------------------------------------------------------
# fw/Makefile -- bare-metal firmware build (riscv64-unknown-elf-gcc)
# Project : riscv-1dcnn-soc-sg13g2
#
# Requires the riscv64-unknown-elf binutils/gcc cross toolchain on PATH.
# Produces build/firmware.hex (full 64 KB BRAM image) for $readmemh.
# -----------------------------------------------------------------------------
CROSS   ?= riscv64-unknown-elf-
ARCH    ?= rv32imc
ABI     ?= ilp32

CC      = $(CROSS)gcc
OBJCOPY = $(CROSS)objcopy
OBJDUMP = $(CROSS)objdump

CFLAGS  = -march=$(ARCH) -mabi=$(ABI) -O2 -g -ffreestanding -nostdlib \
          -ffunction-sections -fdata-sections -Wall -Wextra \
          -Isrc -I../sw_model/vectors
LDFLAGS = -T link.ld -nostdlib -Wl,--gc-sections -Wl,-Map=build/firmware.map

OBJS    = build/startup.o build/main.o build/conv1d_driver.o

all: build/firmware.hex

build:
	mkdir -p build

build/startup.o: startup.S | build
	$(CC) $(CFLAGS) -c $< -o $@

build/%.o: src/%.c src/conv1d_driver.h ../sw_model/vectors/vectors.h | build
	$(CC) $(CFLAGS) -c $< -o $@

build/firmware.elf: $(OBJS) link.ld
	$(CC) $(CFLAGS) $(LDFLAGS) $(OBJS) -o $@
	$(OBJDUMP) -d $@ > build/firmware.lst

build/firmware.bin: build/firmware.elf
	$(OBJCOPY) -O binary $< $@

build/firmware.hex: build/firmware.bin ../tools/makehex.py
	python3 ../tools/makehex.py build/firmware.bin build/firmware.hex 64

clean:
	rm -rf build

.PHONY: all clean
