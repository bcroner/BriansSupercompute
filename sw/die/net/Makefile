# The bare-metal network test on the die (make die-net at the top).
RVGCC   ?= riscv64-unknown-elf-gcc
RVOBJCP ?= riscv64-unknown-elf-objcopy
OUT     ?= ../../../build/die-net
ARCH    := -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany
CFLAGS  := $(ARCH) -O2 -ffreestanding -fno-builtin -nostdlib -nostartfiles -static -Wall -Wl,--no-warn-rwx-segments

all:
	@mkdir -p $(OUT)
	$(RVGCC) $(CFLAGS) -T ../link.ld ../crt.S net_unit.c -o $(OUT)/net_unit.elf
	$(RVOBJCP) -O binary $(OUT)/net_unit.elf $(OUT)/net_unit.bin
	$(RVGCC) $(CFLAGS) -Wa,-I$(OUT) -T ../link.ld ../crt.S net_host.c blob.S -o $(OUT)/host.elf
	$(RVGCC) $(CFLAGS) -T ../link.ld ../crt.S idle.c -o $(OUT)/dctrl.elf
