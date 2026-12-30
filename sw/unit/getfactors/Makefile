RVGCC   := $(shell which riscv64-unknown-elf-gcc riscv64-elf-gcc riscv64-linux-gnu-gcc 2>/dev/null | head -n1)
RVOBJCP := $(shell which riscv64-unknown-elf-objcopy riscv64-elf-objcopy riscv64-linux-gnu-objcopy 2>/dev/null | head -n1)

UNIT_LANES ?= 2
WFLAGS  := -march=rv64imac_zicsr_zifencei_zicbom -mabi=lp64 -mcmodel=medany -O2 -static -nostdlib -nostartfiles
UFLAGS  := -march=rv64gc -mabi=lp64d -mcmodel=medany -O2 -static -nostdlib -nostartfiles

OUT := ../../../build/getfactors

all:
ifeq ($(RVGCC),)
	@echo "ERROR: No riscv64 GCC found in PATH. Install with: brew install riscv64-elf-gcc"
	@exit 1
else
	@mkdir -p $(OUT)
	$(RVGCC) $(WFLAGS) -Wl,--no-warn-rwx-segments -T link.ld entry.S worker_sat3.c -o $(OUT)/worker_sat3.elf
	$(RVOBJCP) -O binary $(OUT)/worker_sat3.elf $(OUT)/worker_sat3.bin
	@ls -lh $(OUT)/worker_sat3.bin
	$(RVGCC) $(WFLAGS) -DNL=$(UNIT_LANES) -Wl,--no-warn-rwx-segments -T die_link.ld die_sat3_unit.S -o $(OUT)/die_sat3_unit.elf
	cp $(OUT)/worker_sat3.bin .
	$(RVGCC) $(UFLAGS) -Wl,--no-warn-rwx-segments getfactors_lanerun.c -o $(OUT)/getfactors_lanerun
	rm -f worker_sat3.bin
endif

clean:
	rm -rf $(OUT) worker_sat3.bin
