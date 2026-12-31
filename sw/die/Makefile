# Host, die-controller and unit programs for the die run (make die-getfactors).
RVGCC   ?= riscv64-unknown-elf-gcc
RVOBJCP ?= riscv64-unknown-elf-objcopy
NUM_UNITS  ?= 4
UNIT_LANES ?= 2
NVARS      ?= 14
NCLAUSES   ?= 64
SEED       ?= 1
PLANT      ?=
LOW        ?=
OUT        ?= ../../build/die

ARCH  := -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany
# the workers also have Zicbom (spec 3): they clean their result line and poll the stop flag
WARCH := -march=rv64imac_zicsr_zifencei_zicbom -mabi=lp64 -mcmodel=medany
CLKDIV_ODD ?= 0
CFLAGS := $(ARCH) -O2 -DCLKDIV_ODD=$(CLKDIV_ODD) -ffreestanding -fno-builtin -nostdlib -nostartfiles -static -Wall -Wl,--no-warn-rwx-segments

all:
	@mkdir -p $(OUT)
	$(RVGCC) $(WARCH) -O2 -static -nostdlib -nostartfiles -Wl,--no-warn-rwx-segments \
	  -T ../unit/getfactors/link.ld ../unit/getfactors/entry.S ../unit/getfactors/worker_sat3.c -o $(OUT)/worker_sat3.elf
	$(RVOBJCP) -O binary $(OUT)/worker_sat3.elf $(OUT)/worker_sat3.bin
	$(RVGCC) $(ARCH) -static -nostdlib -nostartfiles -DNL=$(UNIT_LANES) -Wl,--no-warn-rwx-segments -Ttext=0x80000000 \
	  unit_ctrl.S -o $(OUT)/unit_ctrl.elf
	$(RVOBJCP) -O binary $(OUT)/unit_ctrl.elf $(OUT)/unit_ctrl.bin
	python3 gen_instance.py $(NVARS) $(NCLAUSES) $$(( $(NUM_UNITS) * $(UNIT_LANES) * 16 )) $(SEED) $(OUT)/instance.bin $(PLANT) $(LOW)
	$(RVGCC) $(CFLAGS) -I$(OUT) -Wa,-I$(OUT) -T link.ld crt.S host.c blobs.S -o $(OUT)/host.elf
	$(RVGCC) $(CFLAGS) -T link.ld crt.S dctrl.c -o $(OUT)/dctrl.elf
	@ls -l $(OUT)/worker_sat3.bin $(OUT)/unit_ctrl.bin $(OUT)/instance.bin

clean:
	rm -rf $(OUT)
