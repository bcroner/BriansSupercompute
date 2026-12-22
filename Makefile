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
JOBS    ?= $(shell nproc)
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
	rm -rf build/iss_run build/worker-isa build/worker-isa.stamp build/worker_test.elf build/wrand obj_worker obj_worker.log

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

test: iss-isa worker-lint worker-isa worker-test worker-random
