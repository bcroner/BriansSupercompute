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
#   make unit-test      one unit, bare metal (docs/unit.md); unit-linux boots SMP Linux on it
#   make unit-test-hbm  the same with the unit's HBM partition on the die (spec 5.3)
#   make unit-linux-hbm SMP Linux on it with the partition on the die
#   make worker-sat3    the worker's getfactors solver core against exhaustive search
#   make mesh-test      mega-lane caches and HBM, random traffic against a golden memory
#   make die-lint       the die RTL, -Wall
#   make die-getfactors the die end to end: host, die controllers, 4 units, getfactors 3SAT
#   make die-gals       the same with the units on different clocks (spec 5.5)
#   make cdc-test       the unit-to-mesh clock-domain crossing on its own
#   make pcie-test      the board link to the BriansArch package on its own
#   make die-linux      Linux on the host and die-controller clusters, driving the same run
#   make cluster-linux-pcie  the host's shell driving the board link (spec 9)
#   make die-net        the units' network on the die, bare metal (two units)
#   make die-net-linux  the same under Linux at both ends: the host boots a unit's Linux and they ping
#   make die-net-linux-bridge  two units, bridged on the host; unit 0 pings unit 1
#   make cluster-distro a distribution on the host: Ubuntu 24.04 from an image in HBM
#   make synth          every block through Yosys to ASAP7 cells (docs/synthesis.md)
#   make board-test     the board as two packages: this die's root complex against BriansChip's own RTL
#   make board-linux    the same with the host's Linux and its PCIe driver
#   make cluster-linux  a shell on the host cluster by itself (cluster-linux-dctrl: the die
#                       controllers'); die-linux-shell the host's on the whole die
#   make die-full       the full 256-unit die verilated with -Wall (docs/die.md)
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

.PHONY: iss-isa worker-lint worker-isa worker-test worker-random test clean die-linux die-linux-run die-linux-kernel cdc-test pcie-test pcie-lint die-gals synth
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

LANE_RTL := $(WORKER_RTL) rtl/lane/lane_line_ram.sv rtl/lane/lane.sv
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
CTRL_VFLAGS ?= +define+BRV_WIDTH=2 +define+BRV_ROB=32 +define+BRV_PREGS=96 +define+BRV_ALU=2
CTRL_RTL := rtl/controller/pkg/riscv_mclass_pkg.sv \
       rtl/controller/frontend/tage_predictor.sv rtl/controller/frontend/fetch_10wide.sv rtl/controller/frontend/decode_10wide.sv \
       rtl/controller/backend/rename_10wide.sv rtl/controller/backend/issue_queue.sv rtl/controller/backend/phys_regfile.sv \
       rtl/controller/backend/exec_21pipe_engine.sv rtl/controller/backend/fpu.sv rtl/controller/backend/rob_640.sv \
       rtl/controller/core/riscv_mclass_top.sv rtl/controller/mem/l1i_cache.sv rtl/controller/mem/l1d_cache.sv rtl/controller/mem/tlb_sv39.sv \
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

# The same unit with its HBM partition on the die (spec 5.3): the window at
# 0x1_0000_0000 is not memory here but this unit's slice of the die's HBM,
# reached over the die port, which tb/tb_unit.cpp stands in for.
UHSIM := obj_unit_hbm$(UNIT_LANES)/Vunit
$(UHSIM): $(UNIT_RTL) tb/tb_unit.cpp tb/controller/*.hpp $(SOFTFLOAT)
	verilator -O3 --cc --exe --build -j $(JOBS) -Wno-fatal -Wno-lint -Wno-style --Mdir obj_unit_hbm$(UNIT_LANES) \
	  +define+BRV_TRACE +define+UNIT_LANES=$(UNIT_LANES) +define+UNIT_HBM_MB=$(UNIT_HBM_MB) +define+UNIT_HBM_VIA_DIE $(CTRL_VFLAGS) \
	  --top-module unit $(UNIT_RTL) $(CURDIR)/tb/tb_unit.cpp \
	  -CFLAGS "-O2 -std=c++17 -I$(CURDIR)/tb/controller -I$(SF_INC) -DUNIT_LANES=$(UNIT_LANES) -DUNIT_HBM_MB=$(UNIT_HBM_MB) -DUNIT_HBM_VIA_DIE" \
	  -LDFLAGS "$(CURDIR)/$(SOFTFLOAT)" > obj_unit_hbm.log 2>&1 || (grep -m20 -E "%Error|error" obj_unit_hbm.log; false)

# the same program as unit-test, so the lanes' jobs and results, the controllers'
# loads, stores, atomics and LR/SC in the partition all go over the die port
unit-test-hbm: $(UHSIM) build/unit_test$(UNIT_LANES).elf
	$(UHSIM) +elf=build/unit_test$(UNIT_LANES).elf +maxcycles=20000000
	$(UHSIM) +elf=build/unit_test$(UNIT_LANES).elf +maxcycles=20000000 +extlat=11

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

# The same boot with the unit's HBM partition on the die: most of what Linux allocates,
# page tables included, and all user code then come over the die port. Hours: the boot
# takes about five times the cycles it does with the partition inside the unit.
unit-linux-hbm: $(UHSIM) build/unit-linux/fw_payload.bin
	$(UHSIM) +bin=build/unit-linux/fw_payload.bin@0x80000000 +maxcycles=4000000000 +verbose '+input_after=# ' \
	  '+input=lanerun 2 0 & lanerun 2 1 & wait; echo UNIT-LINUX-$$((40+2))\n' \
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

# ---------------------------------------------------------------- die (step 5)
# The die: units, mega-lane caches and HBM (rtl/mesh, rtl/die/hbm3.sv), the host and
# die-controller clusters (rtl/die/die_cluster.sv), unit control windows (docs/die.md).
NUM_UNITS   ?= 4
ROW_UNITS   ?= 2
HOST_HARTS  ?= 1
DCTRL_HARTS ?= 3
NVARS       ?= 14
NCLAUSES    ?= 64
PLANT       ?=
LOW         ?=
DIE_RTL := $(UNIT_RTL) rtl/die/hbm3.sv rtl/mesh/megalane_mesh.sv rtl/die/die_cluster.sv rtl/die/pcie_link.sv rtl/die/unit_clock.sv rtl/die/unit_port_cdc.sv rtl/die/async_fifo.sv rtl/die/brians_supercompute_die.sv
DIE_G   := -GNUM_UNITS=$(NUM_UNITS) -GROW_UNITS=$(ROW_UNITS) -GUNIT_LANES=$(UNIT_LANES) -GHOST_HARTS=$(HOST_HARTS) -GDCTRL_HARTS=$(DCTRL_HARTS)
# DIE_HBM_MB: the simulated die's HBM (default 16). DIE_UNIT_HBM=local: each
# unit's Linux memory inside the unit instead of behind its die port, for
# simulation speed (rtl/die/brians_supercompute_die.sv, UNIT_HBM_VIA_DIE).
DIE_HBM_MB   ?=
DIE_UNIT_HBM ?=
DIE_X   := $(if $(DIE_HBM_MB),+define+DIE_HBM_MB=$(DIE_HBM_MB)) $(if $(filter local,$(DIE_UNIT_HBM)),+define+DIE_UNIT_HBM_LOCAL)
DSIM    := obj_die$(NUM_UNITS)_r$(ROW_UNITS)_l$(UNIT_LANES)_h$(HOST_HARTS)d$(DCTRL_HARTS)$(if $(DIE_HBM_MB),_m$(DIE_HBM_MB))$(DIE_UNIT_HBM)/Vbrians_supercompute_die

# Mega-lane mesh and HBM alone: random RD/WR/CLEAN/FLUSH from every unit and both edge
# ports against a golden memory, with 4-line slices so lines are evicted all the time,
# then a flush of everything and a full HBM read-back (tb/tb_mesh.cpp)
MESH_CFGS := 4:2 8:4 16:16
mesh-test:
	@for c in $(MESH_CFGS); do n=$${c%:*}; r=$${c#*:}; \
	  verilator -O2 --cc --exe --build -j $(JOBS) -Wno-fatal --top-module megalane_mesh --Mdir obj_mesh_$$n_$$r \
	    -GNUM_UNITS=$$n -GROW_UNITS=$$r -GSLICE_LINES=4 -GHBM_SIM_MB=4 -CFLAGS "-O2 -std=c++17 -DNU=$$n -DRUNITS=$$r" \
	    rtl/die/hbm3.sv rtl/mesh/megalane_mesh.sv $(CURDIR)/tb/tb_mesh.cpp > obj_mesh.log 2>&1 || { tail -20 obj_mesh.log; exit 1; }; \
	  for s in 1 2 3; do obj_mesh_$$n_$$r/Vmegalane_mesh +seed=$$s +ops=20000 | tail -2 | tr '\n' ' '; echo; \
	    obj_mesh_$$n_$$r/Vmegalane_mesh +seed=$$s +ops=20000 > /dev/null || exit 1; done; done

# -Wall lint of the die RTL: at the simulated shape, and the mesh at 256 units (16 x 16)
die-lint:
	@verilator --lint-only -Wall -Wno-fatal +define+UNIT_LANES=$(UNIT_LANES) $(CTRL_VFLAGS) $(DIE_G) --top-module brians_supercompute_die $(DIE_RTL) 2>&1 | \
	  grep -E "^%(Warning|Error)" | grep -E "rtl/(die|mesh|unit|lane|worker)/|%Error" ; test $$? -eq 1
	@verilator --lint-only -Wall --top-module megalane_mesh -GNUM_UNITS=256 rtl/die/hbm3.sv rtl/mesh/megalane_mesh.sv
	@echo "die-lint: die RTL clean at $(NUM_UNITS) units; mesh clean at 256 units (16 mega-lanes of 16)"

# The full die by parameter: 256 units x (17 controllers + 16 lanes x 16 workers), 4 host
# harts, 17 die controllers = 69,909 cores, verilated with -Wall. The unit is a Verilator
# hierarchical block, verilated once (a flat lint needs about 2.5 GB per unit: some 700 GB).
# About 3 minutes and 8 GB (not in the push CI: .github/workflows/die-full.yml runs it by hand). On Debian/Ubuntu's verilator package, hierarchical mode looks
# for /usr/share/verilator/verilator_bin: sudo ln -s /usr/bin/verilator_bin /usr/share/verilator/
die-full:
	@rm -rf obj_die_full
	@verilator --cc --hierarchical -Wall -Wno-fatal -Wno-UNOPTFLAT -Wno-DECLFILENAME --Mdir obj_die_full $(CTRL_VFLAGS) \
	  +define+UNIT_HIER_BLOCK +define+UNIT_LANES=16 +define+DIE_UNITS=256 --top-module brians_supercompute_die $(DIE_RTL) > obj_die_full.log 2>&1 \
	  || { grep -m20 "%Error" obj_die_full.log; exit 1; }
	@grep -E "^%(Warning|Error)" obj_die_full.log | grep -E "rtl/(die|mesh|unit|lane|worker)/" ; test $$? -eq 1
	@echo "die-full: 256-unit die (65,536 workers, 4,352 unit controllers, 17 die controllers, 4 host harts) verilates clean"

die-sw:
	$(MAKE) -C sw/die NUM_UNITS=$(NUM_UNITS) UNIT_LANES=$(UNIT_LANES) PLANT=$(PLANT) LOW=$(LOW) NVARS=$(NVARS) NCLAUSES=$(NCLAUSES)

# The ported solver core (spec 7.4) built for the host: every partition of random
# instances against exhaustive search (tb/tb_worker_sat3.cpp)
SAT3_N ?= 400
build/tb_worker_sat3: tb/tb_worker_sat3.cpp sw/unit/getfactors/worker_sat3.c
	@mkdir -p build
	$(CXX) -O2 -std=c++17 -Wall -Wextra -o $@ tb/tb_worker_sat3.cpp

worker-sat3: build/tb_worker_sat3
	build/tb_worker_sat3 1 $(SAT3_N)
	build/tb_worker_sat3 7 $(SAT3_N)

$(DSIM): $(DIE_RTL) tb/tb_die.cpp tb/elf.hpp
	verilator -O2 --cc --exe --build -j $(JOBS) -Wno-fatal -Wno-lint -Wno-style --Mdir $(dir $(DSIM)) \
	  +define+UNIT_LANES=$(UNIT_LANES) $(CTRL_VFLAGS) $(DIE_G) $(DIE_X) \
	  --top-module brians_supercompute_die $(DIE_RTL) $(CURDIR)/tb/tb_die.cpp \
	  -CFLAGS "-O2 -std=c++17 -I$(CURDIR)/tb -DNUM_UNITS=$(NUM_UNITS)" > obj_die.log 2>&1 || (grep -m20 -E "%Error|error" obj_die.log; false)

# End to end on the die (tb/tb_die.cpp): host -> die controllers -> units -> workers -> back
die-getfactors: $(DSIM) die-sw
	$(DSIM) +maxcycles=40000000

# The same run with the units on different clocks (spec 5.5): every second unit
# at the reference / (CLKDIV_ODD + 1), through its own clock domain and the
# handshake at the mesh boundary (rtl/die/unit_clock.sv, unit_port_cdc.sv).
CLKDIV_ODD ?= 1
die-gals: $(DSIM)
	$(MAKE) -C sw/die NUM_UNITS=$(NUM_UNITS) UNIT_LANES=$(UNIT_LANES) CLKDIV_ODD=$(CLKDIV_ODD)
	$(DSIM) +maxcycles=80000000
	$(MAKE) -C sw/die NUM_UNITS=$(NUM_UNITS) UNIT_LANES=$(UNIT_LANES)

# The crossing between a unit and the mesh, on its own (spec 5.5)
CSIM := obj_cdc/Vunit_port_cdc
$(CSIM): rtl/die/unit_port_cdc.sv tb/tb_cdc.cpp
	verilator -O2 --cc --exe --build -j $(JOBS) -Wall -Wno-fatal --top-module unit_port_cdc --Mdir obj_cdc \
	  -CFLAGS "-O2 -std=c++17" rtl/die/unit_port_cdc.sv $(CURDIR)/tb/tb_cdc.cpp > obj_cdc.log 2>&1 || (tail -30 obj_cdc.log; false)

cdc-test: $(CSIM)
	$(CSIM) +ops=400 +seed=1
	$(CSIM) +ops=400 +seed=7

# The board link to the BriansArch package, on its own (docs/die.md)
PSIM := obj_pcie/Vpcie_link
$(PSIM): rtl/die/pcie_link.sv tb/tb_pcie.cpp
	verilator -O2 --cc --exe --build -j $(JOBS) -Wall -Wno-fatal --top-module pcie_link --Mdir obj_pcie \
	  -CFLAGS "-O2 -std=c++17" rtl/die/pcie_link.sv $(CURDIR)/tb/tb_pcie.cpp > obj_pcie.log 2>&1 || (tail -30 obj_pcie.log; false)

pcie-lint:
	verilator --lint-only -Wall --top-module pcie_link rtl/die/pcie_link.sv

pcie-test: $(PSIM)
	$(PSIM)

# A shell on a cluster by itself (spec 6.1 and 6.2, sw/die/linux/build.sh): the host
# cluster boots a distro base, the die-controller cluster a StripperOS micro
# profile. Each image is OpenSBI with the kernel and its initramfs as payload,
# loaded into that cluster's RAM at 0x8000_0000. The run types a command at the
# shell and passes when the shell answers, so it covers the kernel, user space,
# the PLIC and the console both ways.
DIE_LINUX_W   := build/die-linux
DIE_LINUX_RAM ?= 32
DIE_LINUX_CYC ?= 2000000000

# The image is built for the shape the simulation has, so HOST_HARTS and
# DCTRL_HARTS carry into the device tree and the kernel's NR_CPUS. The die's own
# host cluster has 4 harts (make die-linux HOST_HARTS=4); the default 1 keeps
# the boot short to simulate.
HOST_IMG  := $(DIE_LINUX_W)/fw_payload-host-$(HOST_HARTS).bin
DCTRL_IMG := $(DIE_LINUX_W)/fw_payload-dctrl-$(DCTRL_HARTS).bin

$(HOST_IMG):
	sw/die/linux/build.sh host $(HOST_HARTS) $(DIE_LINUX_RAM) $(DIE_LINUX_W)
	cp $(DIE_LINUX_W)/fw_payload-host.bin $@

$(DCTRL_IMG):
	sw/die/linux/build.sh dctrl $(DCTRL_HARTS) 16 $(DIE_LINUX_W)
	cp $(DIE_LINUX_W)/fw_payload-dctrl.bin $@

# The cluster on its own (rtl/die/die_cluster.sv): the same module the die
# instantiates, with nothing else around it, so a boot is hours rather than the
# days the whole die would take.
CLUSTER_HARTS ?= $(HOST_HARTS)
CLUSTER_RAM   ?= $(DIE_LINUX_RAM)
CLSIM := obj_cluster$(CLUSTER_HARTS)$(if $(filter-out 32,$(CLUSTER_RAM)),_m$(CLUSTER_RAM))/Vdie_cluster
$(CLSIM): $(CTRL_RTL) rtl/die/die_cluster.sv tb/tb_cluster.cpp
	verilator -O3 --cc --exe --build -j $(JOBS) -Wno-fatal -Wno-lint -Wno-style --Mdir $(dir $(CLSIM)) \
	  $(CTRL_VFLAGS) -GNH=$(CLUSTER_HARTS) -GRAM_BYTES=$$(( $(CLUSTER_RAM) * 1024 * 1024 )) \
	  --top-module die_cluster $(CTRL_RTL) rtl/die/die_cluster.sv $(CURDIR)/tb/tb_cluster.cpp \
	  -CFLAGS "-O2 -std=c++17 -I$(CURDIR)/tb" > obj_cluster.log 2>&1 || (grep -m20 -E "%Error|error" obj_cluster.log; false)

# The host cluster with the board link attached, as the die attaches it
# (rtl/die/cluster_with_pcie.sv), so the host's Linux can drive the root complex
# through its driver (sw/die/linux/pcie_rc) without the rest of the die.
PCSIM := obj_clusterpcie$(CLUSTER_HARTS)/Vcluster_with_pcie
$(PCSIM): $(CTRL_RTL) rtl/die/die_cluster.sv rtl/die/pcie_link.sv \
	  rtl/die/cluster_with_pcie.sv tb/tb_cluster.cpp
	verilator -O3 --cc --exe --build -j $(JOBS) -Wno-fatal -Wno-lint -Wno-style \
	  --Mdir obj_clusterpcie$(CLUSTER_HARTS) $(CTRL_VFLAGS) -GNH=$(CLUSTER_HARTS) \
	  -GRAM_BYTES=$$(( $(CLUSTER_RAM) * 1024 * 1024 )) --top-module cluster_with_pcie \
	  $(CTRL_RTL) rtl/die/die_cluster.sv rtl/die/pcie_link.sv \
	  rtl/die/cluster_with_pcie.sv $(CURDIR)/tb/tb_cluster.cpp \
	  -CFLAGS "-O2 -std=c++17 -DWITH_PCIE -I$(CURDIR)/tb" > obj_clusterpcie.log 2>&1 \
	  || (grep -m20 -E "%Error|error" obj_clusterpcie.log; false)

# Boot it and drive the link from the shell: the driver trains it and checks the
# endpoint's mailbox on probe, then sysfs writes a doubleword into the
# endpoint's memory, DMAs it into HBM and DMAs it back.
cluster-linux-pcie: $(HOST_IMG) $(PCSIM)
	$(PCSIM) +bin=$(HOST_IMG)@0x80000000 +maxcycles=$(DIE_LINUX_CYC) '+input_after=# ' \
	  '+input=cd /sys/bus/platform/drivers/brians-pcie-rc/*.pcie-rc; cat link; echo 0x200 > window_addr; echo 0xbadc0ffee0ddf00d > window; echo 0x200 > window_addr; cat window; echo "512 0x40000 8 1" > dma; cat dma; echo 0 > window; echo "512 0x40000 8 2" > dma; echo 0x200 > window_addr; cat window; grep pcie-rc /proc/interrupts; echo PCIE-DRIVER-$$((21 * 2))\n' \
	  '+pass_on=PCIE-DRIVER-42'

# The units' network on the die, bare metal (docs/die.md): the rings of
# sw/die/linux/driver/bscnet.h between the host and each unit, in the unit's HBM
# partition, with the unit woken by the die's interrupt and the host by the
# unit's event. Two units in two mega-lanes.
die-net:
	$(MAKE) die-net-run NUM_UNITS=2 ROW_UNITS=1 UNIT_LANES=1
die-net-run: $(DSIM)
	$(MAKE) -C sw/die/net OUT=$(CURDIR)/build/die-net
	$(DSIM) +dir=build/die-net '+plain=DIE-NET PASS' +unit_consoles +maxcycles=20000000

# The units' network under Linux at both ends (docs/die.md): the host boots,
# loads a unit's Linux from its own file system into the unit, starts it and
# brings up its end of the link; the unit's Linux boots, brings up its end and
# pings the host; the host pings the unit. One unit, with its Linux memory
# inside the unit so that it boots in a tenth of the cycles; the rings are in
# its HBM partition on the die either way. Hours.
NET_W := build/die-linux
UNET_W := build/unit-linux-net
die-net-linux:
	$(MAKE) die-net-linux-run NUM_UNITS=1 ROW_UNITS=1 UNIT_LANES=1 HOST_HARTS=1 DCTRL_HARTS=1 DIE_HBM_MB=68 DIE_UNIT_HBM=local
$(UNET_W)/fw_payload.bin: sw/unit/linux/* sw/die/linux/driver/bscnet.h
	HBM_MB=64 sh sw/unit/linux/build.sh 1 $(UNET_W)
$(NET_W)/fw_payload-host-net.bin: $(UNET_W)/fw_payload.bin sw/die/linux/build.sh sw/die/linux/bsc.c sw/die/linux/driver/*
	rm -rf $(NET_W)/busybox-host
	UNIT_FW=$(CURDIR)/$(UNET_W)/fw_payload.bin sh sw/die/linux/build.sh host 1 32 $(NET_W)
	cp $(NET_W)/fw_payload-host.bin $@
die-net-linux-run: $(DSIM) $(NET_W)/fw_payload-host-net.bin
	$(DSIM) +host_bin=$(NET_W)/fw_payload-host-net.bin@0x80000000 +maxcycles=2000000000 '+input_after=# ' \
	  '+input=bsc info; bsc console > /tmp/u & bsc boot 0 /lib/unit.bin; ifconfig bsc0 10.0.0.1 netmask 255.255.255.0 up; until grep -q UNIT-NET-42 /tmp/u; do sleep 1; done; cat /tmp/u; ifconfig bsc0; ping -c 2 -W 30 10.0.0.2 && echo HOST-NET-$$((40 + 2))\n' \
	  '+pass_on=HOST-NET-42'

# A distribution on the host cluster (spec 6.1, 7.5; sw/die/linux/build-distro.sh):
# a kernel with what a distribution expects and Ubuntu 24.04 for riscv64 as its
# root file system, an image in die HBM that Linux mounts through its pmem
# driver. Boots to a shell on that root and runs its own programs. The host
# cluster by itself, with 256 MB, the testbench standing in for HBM.
DISTRO_W := build/host-distro
$(DISTRO_W)/fw_payload-distro.bin: sw/die/linux/build-distro.sh sw/die/linux/distro.config sw/die/linux/init-distro.sh sw/die/linux/gen_dts.py sw/die/linux/driver/*
	sh sw/die/linux/build-distro.sh 1 256 $(DISTRO_W)
cluster-distro:
	$(MAKE) cluster-distro-run CLUSTER_HARTS=1 CLUSTER_RAM=256
cluster-distro-run: $(DISTRO_W)/fw_payload-distro.bin $(CLSIM)
	$(CLSIM) +bin=$(DISTRO_W)/fw_payload-distro.bin@0x80000000 +hbm_bin=$(DISTRO_W)/rootfs.squashfs@$$(cat $(DISTRO_W)/root.off) \
	  +maxcycles=4000000000 '+input_after=# ' \
	  '+input=head -2 /etc/os-release; uname -srm; dpkg --version | head -1; apt --version; ls /usr/bin | wc -l; df -h / | tail -1; free -m | head -2; ip -br link; echo DISTRO-$$((40 + 2))\n' \
	  '+pass_on=DISTRO-42'

# The same on the die as it is (docs/die.md): two units in two mega-lanes, each
# unit's Linux with its memory in its HBM partition behind the die port, the
# die controllers' cluster beside them. The host boots both from its file
# system, bridges their two links, and unit 0 pings unit 1 through the host.
# Many hours.
die-net-linux-full:
	$(MAKE) die-net-linux-full-run NUM_UNITS=2 ROW_UNITS=1 UNIT_LANES=1 HOST_HARTS=1 DCTRL_HARTS=1 DIE_HBM_MB=132
# the same two units, bridged, with their Linux memory inside them (simulation
# only, as in die-net-linux): a quarter of the time
die-net-linux-bridge:
	$(MAKE) die-net-linux-full-run NUM_UNITS=2 ROW_UNITS=1 UNIT_LANES=1 HOST_HARTS=1 DCTRL_HARTS=1 DIE_HBM_MB=132 DIE_UNIT_HBM=local
die-net-linux-full-run: $(DSIM) $(NET_W)/fw_payload-host-net.bin
	$(DSIM) +host_bin=$(NET_W)/fw_payload-host-net.bin@0x80000000 +maxcycles=4000000000 +unit_consoles '+input_after=# ' \
	  '+input=bsc info; bsc console > /tmp/u & brctl addbr br0; brctl setfd br0 0; bsc boot 0 /lib/unit.bin; bsc boot 1 /lib/unit.bin; brctl addif br0 bsc0; brctl addif br0 bsc1; ifconfig bsc0 up; ifconfig bsc1 up; ifconfig br0 10.0.0.1 netmask 255.255.255.0 up; until [ $$(grep -c UNIT-NET-42 /tmp/u) = 2 ]; do sleep 1; done; bsc type 0 "ping -c 2 -W 30 10.0.0.3 && echo PEER-\\$$((40 + 2))"; until grep -q PEER-42 /tmp/u; do sleep 1; done; cat /tmp/u; brctl show; echo DIE-NET-LINUX-$$((40 + 2))\n' \
	  '+pass_on=DIE-NET-LINUX-42'

# Synthesis to ASAP7 cells, block by block (docs/synthesis.md). Hours, and one
# Yosys at a time: the larger blocks take 9 GB and more.
synth:
	synth/all.sh
	python3 synth/rollup.py

# The board as two packages (spec section 9): this die's host cluster and root
# complex against BriansChip's own RTL, each verilated from its own repository
# and joined at the PCIe link's pins (tb/tb_board.cpp). BRIANSCHIP is a checkout
# of bcroner/BriansChip; one is cloned into build/ if it is not given.
BRIANSCHIP ?= build/BriansChip
BOARD_HARTS ?= 1
VROOT := $(shell verilator --getenv VERILATOR_ROOT 2>/dev/null)
# which build of the chip: its simulator's configuration (4 harts, 2 GPU groups)
# by default; BOARD_CHIP_SIMP asks BriansChip's Makefile for another
BOARD_CHIP_LIB  ?= obj_lib
BOARD_CHIP_SIMP ?=
BOARD_LIGHT := -GNUM_CORES=1 -GGROUPS=1 -GUNITS=32 -GNCH=4 -GDMA_CH=2 -GLANES=4
BSIM  := obj_board$(BOARD_HARTS)/Vboard-$(BOARD_CHIP_LIB)

$(BRIANSCHIP)/Makefile:
	git clone -q https://github.com/bcroner/BriansChip $(BRIANSCHIP)

# the other package, as its own Makefile builds it, and the program its harts run
board-chip: $(BRIANSCHIP)/Makefile
	$(MAKE) -C $(BRIANSCHIP) board-lib pcie-board-sw BOARD_LIB=$(BOARD_CHIP_LIB) \
	  $(if $(BOARD_CHIP_SIMP),BOARD_SIMP="$(BOARD_CHIP_SIMP)")

obj_board$(BOARD_HARTS)/host/libVcluster_with_pcie.a: $(CTRL_RTL) rtl/die/die_cluster.sv \
	  rtl/die/pcie_link.sv rtl/die/cluster_with_pcie.sv
	@mkdir -p obj_board$(BOARD_HARTS)
	verilator -O3 --cc --build -j $(JOBS) -Wno-fatal -Wno-lint -Wno-style \
	  --Mdir obj_board$(BOARD_HARTS)/host $(CTRL_VFLAGS) -GNH=$(BOARD_HARTS) "-GEXT_EP=1'b1" \
	  -GRAM_BYTES=$$(( $(CLUSTER_RAM) * 1024 * 1024 )) --top-module cluster_with_pcie \
	  $(CTRL_RTL) rtl/die/die_cluster.sv rtl/die/pcie_link.sv \
	  rtl/die/cluster_with_pcie.sv -CFLAGS "-O2 -std=c++20" > obj_board.log 2>&1 \
	  || (grep -m20 -E "%Error|error" obj_board.log; false)

# one executable holding both models: Verilator prefixes each model's classes
# with its top module's name, so the two packages' copies of the same core
# (different versions of it, under the same module names) do not meet
$(BSIM): obj_board$(BOARD_HARTS)/host/libVcluster_with_pcie.a tb/tb_board.cpp board-chip
	$(CXX) -O2 -std=c++20 $$(cat $(BRIANSCHIP)/$(BOARD_CHIP_LIB)/tbflags) -Iobj_board$(BOARD_HARTS)/host -I$(BRIANSCHIP)/$(BOARD_CHIP_LIB) \
	  -I$(VROOT)/include -I$(VROOT)/include/vltstd tb/tb_board.cpp \
	  obj_board$(BOARD_HARTS)/host/libVcluster_with_pcie.a $(BRIANSCHIP)/$(BOARD_CHIP_LIB)/libVbrians_chip.a \
	  obj_board$(BOARD_HARTS)/host/libverilated.a -pthread -latomic -o $@

build/board/host_board.bin: sw/board/host_board.c sw/die/crt.S sw/die/link.ld sw/die/die.h
	@mkdir -p build/board
	$(RVGCC) -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany -O2 -ffreestanding -fno-builtin -nostdlib \
	  -nostartfiles -static -Wall -Wl,--no-warn-rwx-segments -T sw/die/link.ld sw/die/crt.S sw/board/host_board.c \
	  -o build/board/host_board.elf
	riscv64-unknown-elf-objcopy -O binary build/board/host_board.elf $@

# Bare metal on both sides: link, mailbox, memory both ways, coherence, DMA
board-test: $(BSIM) build/board/host_board.bin
	$(BSIM) +hostbin=build/board/host_board.bin@0x80000000 +chipelf=$(BRIANSCHIP)/build/sw/pcie_board.elf

# The host's Linux and its driver against the real chip: the same commands as
# cluster-linux-pcie, but the endpoint's memory is BriansChip's HBM and the
# mailbox is answered by BriansChip's software. The chip is most of the cost of
# every cycle, so this run takes it with one hart and one GPU group: the
# endpoint, fabric, HBM ports and the hart that answers are all still there.
board-linux:
	$(MAKE) board-linux-run BOARD_HARTS=$(CLUSTER_HARTS) BOARD_CHIP_LIB=obj_lib_light BOARD_CHIP_SIMP="$(BOARD_LIGHT)"
board-linux-run: $(HOST_IMG) $(BSIM)
	$(BSIM) +hostbin=$(HOST_IMG)@0x80000000 +chipelf=$(BRIANSCHIP)/build/sw/pcie_board.elf +maxcycles=$(DIE_LINUX_CYC) \
	  '+input_after=# ' \
	  '+input=cd /sys/bus/platform/drivers/brians-pcie-rc/*.pcie-rc; cat link; echo 0x100200 > window_addr; echo 0xbadc0ffee0ddf00d > window; echo 0x100200 > window_addr; cat window; echo "0x100200 0x40000 8 1" > dma; cat dma; echo 0x100200 > window_addr; echo 0 > window; echo "0x100200 0x40000 8 2" > dma; echo 0x100200 > window_addr; cat window; echo 0xa100000000100200 > mbox; cat mbox; grep pcie-rc /proc/interrupts; echo BOARD-LINUX-$$((21 * 2))\n' \
	  '+pass_on=BOARD-LINUX-42'

cluster-linux: $(HOST_IMG) $(CLSIM)
	$(CLSIM) +bin=$(HOST_IMG)@0x80000000 +maxcycles=$(DIE_LINUX_CYC) \
	  '+input_after=# ' '+input=uname -a; nproc; echo CLUSTER-LINUX-$$((21 * 2))\n' '+pass_on=CLUSTER-LINUX-42'

# the die-controller cluster's own profile, on as many harts as the die
# simulation gives it (one per mega-lane, plus the coordinator)
cluster-linux-dctrl:
	$(MAKE) cluster-linux-dctrl-run CLUSTER_HARTS=$(DCTRL_HARTS) CLUSTER_RAM=16

cluster-linux-dctrl-run: $(DCTRL_IMG) $(CLSIM)
	$(CLSIM) +bin=$(DCTRL_IMG)@0x80000000 +maxcycles=$(DIE_LINUX_CYC) \
	  '+input_after=# ' '+input=nproc; echo CLUSTER-LINUX-$$((21 * 2))\n' '+pass_on=CLUSTER-LINUX-42'

# The host's shell on the whole die (2 units of 1 lane), with the units and the link
# behind their drivers: 50 million cycles and more, a couple of hours.
die-linux-shell:
	$(MAKE) die-linux-shell-run NUM_UNITS=2 ROW_UNITS=2 UNIT_LANES=1

die-linux-shell-run: $(HOST_IMG) $(DSIM)
	$(DSIM) +host_bin=$(HOST_IMG)@0x80000000 +maxcycles=$(DIE_LINUX_CYC) \
	  '+input_after=# ' '+input=uname -a; ls /dev/bsc /dev/bscpcie && echo DIE-LINUX-$$((21 * 2))\n' '+pass_on=DIE-LINUX-42'

# Linux on the host and die-controller clusters (spec 6.1, 7.5; docs/die.md):
# both boot Linux 6.12 under OpenSBI from their own 32 MB, and their /init is
# the same host and die-controller program as the bare-metal run, as a Linux
# user program on the die's drivers (sw/die/linux/driver). die-linux-kernel builds
# the kernel once (about 5 minutes); die-linux builds the rest and runs it.
DL := build/die-linux
LINUX_CYCLES ?= 80000000
die-linux-kernel:
	sh sw/die/linux/build-kernel.sh $(DL)

# A smaller die than die-getfactors (2 units of 1 lane, 1 mega-lane), so the
# simulation keeps up with two Linux boots: 30 million cycles, about half an hour.
die-linux:
	$(MAKE) die-linux-run NUM_UNITS=2 ROW_UNITS=2 UNIT_LANES=1

die-linux-run: $(DSIM) die-sw
	sh sw/die/linux/build-job.sh $(HOST_HARTS) $(DCTRL_HARTS) $(DL)
	$(DSIM) +maxcycles=$(LINUX_CYCLES) +linux +dir=$(DL) \
	  +host_bin=$(DL)/host-fw_payload.bin@0x80000000 +host_bin=$(DL)/host-initramfs.cpio.gz@0x81800000 \
	  +dctrl_bin=$(DL)/dctrl-fw_payload.bin@0x80000000 +dctrl_bin=$(DL)/dctrl-initramfs.cpio.gz@0x81800000
