# BriansSupercompute build and verification.
#
#   make iss-isa        riscv-tests on the worker reference model alone
#   make worker-lint    Verilator -Wall lint of the worker core
#   make worker-isa     riscv-tests on the worker RTL, in lockstep with the model
#   make worker-test    directed test (fetch/data PMP, MPRV, CBO, counters, WFI, interrupts)
#   make worker-random  random programs on the worker RTL, in lockstep, with random
#                       bus wait states and interrupts (RANDOM_N programs)
#   make test           everything above
#
# Needs riscv64-unknown-elf-gcc, Verilator 5, a C++17 compiler.

RVGCC   ?= riscv64-unknown-elf-gcc
WFLAGS  := -march=rv64imac_zicsr_zifencei_zicbom -mabi=lp64 -mcmodel=medany -static -nostdlib -nostartfiles
CXX     ?= g++
JOBS    ?= $(shell nproc 2>/dev/null || sysctl -n hw.ncpu)
RVTESTS_COMMIT := d11abcf43810c3f3abcb3e033d4b7de165cd07e7

# riscv-tests suites for the worker: user-level I, M, A, C and machine-level.
# Skipped: rv64ui-p-ma_data (needs misaligned data accesses in hardware; the
# worker traps them, which the rv64mi misaligned tests cover) and
# rv64mi-p-breakpoint (needs the debug trigger module, which the worker lacks).
WORKER_SUITES := rv64ui rv64um rv64ua rv64uc rv64mi
WORKER_SKIP   := rv64ui-p-ma_data rv64mi-p-breakpoint

WORKER_RTL := rtl/worker/worker_pmp.sv rtl/worker/worker_muldiv.sv rtl/worker/worker_core.sv

.PHONY: iss-isa worker-lint worker-isa worker-test worker-random test clean
RANDOM_N ?= 20

build/riscv-tests:
	git clone --recursive https://github.com/riscv-software-src/riscv-tests build/riscv-tests
	cd build/riscv-tests && git checkout -q $(RVTESTS_COMMIT) && git submodule update -q --init --recursive

build/worker-isa.stamp: build/riscv-tests
	rm -rf build/worker-isa && mkdir -p build/worker-isa
	cd build/riscv-tests/isa && for s in $(WORKER_SUITES); do for f in $$s/*.S; do \
	  n=$$s-p-$$(basename $$f .S); case " $(WORKER_SKIP) " in *" $$n "*) continue;; esac; \
	  $(RVGCC) $(WFLAGS) -fvisibility=hidden -I../env/p -Imacros/scalar -T../env/p/link.ld $$f -o $(CURDIR)/build/worker-isa/$$n || exit 1; \
	done; done
	touch $@

build/iss_run: tb/iss_run.cpp tb/worker_iss.hpp tb/elf.hpp
	mkdir -p build
	$(CXX) -O2 -std=c++17 -Wall -o $@ tb/iss_run.cpp

iss-isa: build/iss_run build/worker-isa.stamp
	build/iss_run build/worker-isa/*

worker-lint:
	verilator --lint-only -Wall --top-module worker_core $(WORKER_RTL)

clean:
	rm -rf build/iss_run build/worker-isa build/worker-isa.stamp build/worker_test.elf build/wrand obj_worker obj_worker.log build/lane_test.elf build/lrand obj_lane obj_lane.log

WSIM := obj_worker/Vworker_core
$(WSIM): $(WORKER_RTL) tb/tb_worker.cpp tb/worker_iss.hpp tb/elf.hpp
	verilator -O2 --cc --exe --build -j $(JOBS) -Wno-fatal --top-module worker_core --Mdir obj_worker \
	  -CFLAGS "-O2 -std=c++17 -I$(CURDIR)/tb" $(WORKER_RTL) tb/tb_worker.cpp > obj_worker.log 2>&1 || (tail -30 obj_worker.log; false)

worker-isa: $(WSIM) build/worker-isa.stamp
	$(WSIM) $$(for e in build/worker-isa/*; do echo +elf=$$e; done)
	$(WSIM) +wait=40 +seed=7 $$(for e in build/worker-isa/*; do echo +elf=$$e; done)

build/worker_test.elf: sw/worker/worker_test.S sw/worker/link.ld
	mkdir -p build
	$(RVGCC) $(WFLAGS) -T sw/worker/link.ld $< -o $@

worker-test: $(WSIM) build/worker_test.elf
	$(WSIM) +elf=build/worker_test.elf
	$(WSIM) +elf=build/worker_test.elf +wait=40 +seed=3
	$(WSIM) +elf=build/worker_test.elf +wait=70 +seed=9

worker-random: $(WSIM)
	rm -rf build/wrand && mkdir -p build/wrand
	for s in $$(seq 1 $(RANDOM_N)); do python3 tb/gen_worker_random.py $$s 3000 > build/wrand/r$$s.S && \
	  $(RVGCC) $(WFLAGS) -T sw/worker/link.ld build/wrand/r$$s.S -o build/wrand/r$$s.elf || exit 1; done
	$(WSIM) +wait=30 +irq=2 +seed=5 $$(for s in $$(seq 1 $(RANDOM_N)); do echo +elf=build/wrand/r$$s.elf; done)
	$(WSIM) +wait=0 +irq=0 $$(for s in $$(seq 1 $(RANDOM_N)); do echo +elf=build/wrand/r$$s.elf; done)

test: iss-isa worker-lint worker-isa worker-test worker-random lane-lint lane-isa lane-test lane-random

LANE_RTL := $(WORKER_RTL) rtl/lane/lane.sv
LSIM := obj_lane/Vlane
$(LSIM): $(LANE_RTL) tb/tb_lane.cpp tb/worker_iss.hpp tb/elf.hpp
	verilator -O1 --cc --exe --build -j $(JOBS) -Wno-fatal --top-module lane --Mdir obj_lane \
	  -CFLAGS "-O1 -std=c++17 -I$(CURDIR)/tb" $(LANE_RTL) $(CURDIR)/tb/tb_lane.cpp > obj_lane.log 2>&1 || (tail -30 obj_lane.log; false)

LANE_RANDOM_N ?= 6

lane-lint:
	verilator --lint-only -Wall --top-module lane $(LANE_RTL)

# every worker riscv-test through worker 0 of a lane: cached, and with every set pinned (uncached)
lane-isa: $(LSIM) build/worker-isa.stamp
	@for e in build/worker-isa/*; do $(LSIM) +elf=$$e +workers=1 +memlat=8 +seed=3 || exit 1; done | tail -1
	@for e in build/worker-isa/*; do $(LSIM) +elf=$$e +workers=1 +memlat=2 +pin=ffffffffffffffff || exit 1; done | tail -1
	@echo "lane-isa: all $$(ls build/worker-isa | wc -l) tests pass, cached and uncached"

build/lane_test.elf: sw/lane/lane_test.S sw/worker/link.ld
	@mkdir -p build
	$(RVGCC) $(WFLAGS) -T sw/worker/link.ld $< -o $@

lane-test: $(LSIM) build/lane_test.elf
	$(LSIM) +elf=build/lane_test.elf +workers=16 +memlat=0 +check_db
	$(LSIM) +elf=build/lane_test.elf +workers=16 +memlat=20 +seed=4 +check_db
	$(LSIM) +elf=build/lane_test.elf +workers=16 +memlat=5 +pin=0004000400040004 +check_db

# all 16 workers run one random program over overlapping data, in lockstep with 16 models;
# at the end the lane cleans every line and unit memory must equal the models' memory
lane-random: $(LSIM)
	rm -rf build/lrand && mkdir -p build/lrand
	for s in $$(seq 1 $(LANE_RANDOM_N)); do python3 tb/gen_worker_random.py $$s 2000 --lane > build/lrand/l$$s.S && \
	  $(RVGCC) $(WFLAGS) -T sw/worker/link.ld build/lrand/l$$s.S -o build/lrand/l$$s.elf || exit 1; done
	for s in $$(seq 1 $(LANE_RANDOM_N)); do \
	  $(LSIM) +elf=build/lrand/l$$s.elf +workers=16 +memlat=8 +seed=$$s && \
	  $(LSIM) +elf=build/lrand/l$$s.elf +workers=16 +memlat=3 +irq=2 +seed=$$s +pin=0004000400040004 || exit 1; done

# ---------------------------------------------------------------- unit (step 4)
UNIT_LANES ?= 2
UNIT_HBM_MB ?= 64
CTRL_VFLAGS ?= +define+BRV_WIDTH=2 +define+BRV_ROB=32
CTRL_RTL := rtl/controller/pkg/riscv_mclass_pkg.sv \
       rtl/controller/frontend/tage_predictor.sv rtl/controller/frontend/fetch_10wide.sv rtl/controller/frontend/decode_10wide.sv \
       rtl/controller/backend/rename_10wide.sv rtl/controller/backend/issue_queue.sv rtl/controller/backend/phys_regfile.sv \
       rtl/controller/backend/exec_21pipe_engine.sv rtl/controller/backend/fpu.sv rtl/controller/backend/rob_640.sv \
       rtl/controller/core/riscv_mclass_top.sv rtl/controller/mem/l1d_cache.sv rtl/controller/mem/tlb_sv39.sv \
       rtl/controller/mem/pmp_check.sv rtl/controller/riscv_soc_tile.sv rtl/controller/uart16550.sv rtl/controller/plic.sv
UNIT_RTL := $(CTRL_RTL) $(LANE_RTL) rtl/unit/unit.sv

# Berkeley SoftFloat 3 with RISC-V NaN rules, for the controllers' reference model (F/D)
SOFTFLOAT_COMMIT := c7108fe
SOFTFLOAT := build/softfloat/build/Linux-x86_64-GCC/softfloat.a
SF_INC    := $(CURDIR)/build/softfloat/source/include
$(SOFTFLOAT):
	rm -rf build/softfloat && mkdir -p build
	git clone -q https://github.com/ucb-bar/berkeley-softfloat-3 build/softfloat
	cd build/softfloat && git checkout -q $(SOFTFLOAT_COMMIT)
	$(MAKE) -s -C build/softfloat/build/Linux-x86_64-GCC SPECIALIZE_TYPE=RISCV

USIM := obj_unit$(UNIT_LANES)/Vunit
$(USIM): $(UNIT_RTL) tb/tb_unit.cpp tb/controller/*.hpp $(SOFTFLOAT)
	verilator -O3 --cc --exe --build -j $(JOBS) -Wno-fatal -Wno-lint -Wno-style --Mdir obj_unit$(UNIT_LANES) \
	  +define+BRV_TRACE +define+UNIT_LANES=$(UNIT_LANES) +define+UNIT_HBM_MB=$(UNIT_HBM_MB) $(CTRL_VFLAGS) --top-module unit $(UNIT_RTL) $(CURDIR)/tb/tb_unit.cpp \
	  -CFLAGS "-O2 -std=c++17 -I$(CURDIR)/tb/controller -I$(SF_INC) -DUNIT_LANES=$(UNIT_LANES) -DUNIT_HBM_MB=$(UNIT_HBM_MB)" \
	  -LDFLAGS "$(CURDIR)/$(SOFTFLOAT)" > obj_unit.log 2>&1 || (grep -m20 -E "%Error|error" obj_unit.log; false)

unit-sim: $(USIM)

build/unit_test$(UNIT_LANES).elf: sw/unit/unit_test.S sw/unit/link.ld
	@mkdir -p build
	$(RVGCC) -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany -static -nostdlib -nostartfiles \
	  -DNL=$(UNIT_LANES) -DHBM_BYTES='($(UNIT_HBM_MB) << 20)' -Wl,--no-warn-rwx-segments -T sw/unit/link.ld $< -o $@

# NL lane controllers drive their lanes at once, twice each; the controllers in lockstep with their model
unit-test: $(USIM) build/unit_test$(UNIT_LANES).elf
	$(USIM) +elf=build/unit_test$(UNIT_LANES).elf +maxcycles=20000000

# the unit at full size (16 lanes, 17 controllers): no warnings in the unit or lane RTL
unit-lint:
	@verilator --lint-only -Wall -Wno-fatal +define+UNIT_LANES=16 $(CTRL_VFLAGS) --top-module unit $(UNIT_RTL) 2>&1 | \
	  grep -E "^%(Warning|Error)" | grep -E "rtl/(unit|lane|worker)/|%Error" ; test $$? -eq 1
	@echo "unit-lint: unit, lane and worker RTL clean at 16 lanes"

# OpenSBI + SMP Linux + BusyBox + lanerun for the unit, in 8 MB (sw/unit/linux/build.sh)
build/unit-linux/fw_payload.bin: sw/unit/linux/*
	sh sw/unit/linux/build.sh $(UNIT_LANES)

# Boot it on the unit simulator (hours of simulation) and run jobs on every lane from the shell,
# two lanerun processes at once (SMP), then all lanes from one process
unit-linux: $(USIM) build/unit-linux/fw_payload.bin
	$(USIM) +bin=build/unit-linux/fw_payload.bin@0x80000000 +maxcycles=4000000000 +verbose '+input_after=# ' \
	  '+input=grep -c ^processor /proc/cpuinfo; free; head -c 1048576 /dev/zero > /tmp/big && wc -c /tmp/big && free && rm /tmp/big; lanerun 2 0 & lanerun 2 1 & wait; lanerun 2 1 0 && echo UNIT-LINUX-$$((40+2))\n' \
	  '+exit_on=UNIT-LINUX-42'

# The full unit (17 controllers, 16 lanes, 256 workers) booting SMP Linux: about a day or more of
# simulation. Uses the prebuilt image (prebuilt/unit16-fw_payload.bin, from sw/unit/linux/build.sh 16),
# so it needs only Verilator and a C++ compiler (macOS: brew install verilator). Console in
# build/unit16-linux.log. On a Mac run it as: caffeinate -i make unit-linux-full
UNIT16_FW ?= prebuilt/unit16-fw_payload.bin
unit-linux-full:
	@mkdir -p build
	$(MAKE) unit-sim UNIT_LANES=16
	obj_unit16/Vunit +bin=$(UNIT16_FW)@0x80000000 +maxcycles=20000000000 +verbose '+input_after=# ' \
	  '+input=grep -c ^processor /proc/cpuinfo; free; lanerun 16 0 & lanerun 16 1 & lanerun 16 2 & lanerun 16 3 & lanerun 16 4 & lanerun 16 5 & lanerun 16 6 & lanerun 16 7 & lanerun 16 8 & lanerun 16 9 & lanerun 16 10 & lanerun 16 11 & lanerun 16 12 & lanerun 16 13 & lanerun 16 14 & lanerun 16 15 & wait; lanerun 16 15 14 13 12 11 10 9 8 7 6 5 4 3 2 1 0 && echo UNIT-LINUX-$$((40+2))\n' \
	  '+exit_on=UNIT-LINUX-42' 2>&1 | tee build/unit16-linux.log

# ---------------------------------------------------------------- die mesh (step 5)
NUM_UNITS ?= 2
DIE_RTL := $(UNIT_RTL) rtl/mesh/megalane_mesh.sv rtl/die/brians_supercompute_die.sv
DSIM := obj_die$(NUM_UNITS)_l$(UNIT_LANES)/Vbrians_supercompute_die

die-lint:
	@verilator --lint-only -Wall -Wno-fatal -GNUM_UNITS=256 +define+UNIT_LANES=16 $(CTRL_VFLAGS) --top-module brians_supercompute_die $(DIE_RTL) 2>&1 | \
	  grep -E "^%(Warning|Error)" | grep -E "rtl/(die|mesh|unit|lane|worker)/|%Error" ; test $$? -eq 1
	@echo "die-lint: 256-unit (65,536-worker) die, mesh, unit, lane and worker RTL clean"

getfactors-sw:
	$(MAKE) -C sw/unit/getfactors UNIT_LANES=$(UNIT_LANES)

$(DSIM): $(DIE_RTL) tb/tb_die_sat3.cpp tb/elf.hpp
	verilator -O2 --cc --exe --build -j $(JOBS) -Wno-fatal -Wno-lint -Wno-style --Mdir obj_die$(NUM_UNITS)_l$(UNIT_LANES) \
	  +define+UNIT_LANES=$(UNIT_LANES) +define+UNIT_HBM_MB=$(UNIT_HBM_MB) $(CTRL_VFLAGS) \
	  -GNUM_UNITS=$(NUM_UNITS) -GUNIT_LANES=$(UNIT_LANES) -GUNIT_HBM_MB=$(UNIT_HBM_MB) \
	  --top-module brians_supercompute_die $(DIE_RTL) $(CURDIR)/tb/tb_die_sat3.cpp \
	  -CFLAGS "-O2 -std=c++17 -I$(CURDIR)/tb -DNUM_UNITS=$(NUM_UNITS) -DUNIT_LANES=$(UNIT_LANES)"

die-sat3: $(DSIM) getfactors-sw
	$(DSIM)

die-sat3-256:
	$(MAKE) die-sat3 NUM_UNITS=4 UNIT_LANES=4
