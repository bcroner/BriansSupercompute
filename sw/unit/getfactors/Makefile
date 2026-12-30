RVGCC   := $(shell which riscv64-unknown-elf-gcc riscv64-elf-gcc riscv64-linux-gnu-gcc 2>/dev/null | head -n1)
RVOBJCP := $(shell which riscv64-unknown-elf-objcopy riscv64-elf-objcopy riscv64-linux-gnu-objcopy 2>/dev/null | head -n1)

WFLAGS  := -march=rv64imac_zicsr_zifencei_zicbom -mabi=lp64 -mcmodel=medany -O2 -static -nostdlib -nostartfiles
UFLAGS  := -march=rv64gc -mabi=lp64d -mcmodel=medany -O2 -static -nostdlib -nostartfiles

OUT := ../../../build/getfactors

all:
ifeq ($(RVGCC),)
	@echo "NOTE: No riscv64 GCC found in PATH (install via: brew install riscv64-elf-gcc). Building host dry-run verifier instead."
	@mkdir -p $(OUT)
	clang++ -std=c++20 -O2 -DHOST_DRY_RUN -x c++ - << 'EOC' -o $(OUT)/getfactors_host_verify && $(OUT)/getfactors_host_verify
#include <cstdio>
#include <cstdint>
extern "C" {
#include "worker_sat3.c"
}
int main() {
    alignas(64) uint8_t arena[0x12000] = {};
    auto* hdr = reinterpret_cast<sat3_header_t*>(arena + 0x10800);
    auto* clauses = reinterpret_cast<sat3_clause_t*>(arena + 0x10820);
    hdr->num_vars = 16; hdr->num_clauses = 64; hdr->chops = 8; hdr->total_workers = 256;
    uint64_t secret_z = 0xB5A3ULL;
    for (uint32_t c = 0; c < hdr->num_clauses; c++) {
        int16_t v0 = (c % 16) + 1, v1 = ((c * 3 + 1) % 16) + 1, v2 = ((c * 7 + 2) % 16) + 1;
        clauses[c].lit[0] = ((secret_z >> (v0 - 1)) & 1ULL) ? v0 : -v0;
        clauses[c].lit[1] = (c & 1) ? v1 : -v1;
        clauses[c].lit[2] = (c & 2) ? v2 : -v2;
    }
    uint64_t witness = 0, winner = 0;
    for (uint64_t w = 0; w < 256; w++) {
        uint64_t r = getfactors_worker_main(w, reinterpret_cast<uint64_t>(arena));
        if (r & (1ULL << 63)) { witness = r & ~(1ULL << 63); winner = w; }
    }
    std::printf("getfactors_host_verify: workers=256 chops=8 winner=worker_%llu witness=0x%llx (expected=0x%llx)\n",
                (unsigned long long)winner, (unsigned long long)witness, (unsigned long long)secret_z);
    return (witness == secret_z && winner == 181) ? 0 : 1;
}
EOC
else
	@mkdir -p $(OUT)
	$(RVGCC) $(WFLAGS) -Wl,--no-warn-rwx-segments -T link.ld entry.S worker_sat3.c -o $(OUT)/worker_sat3.elf
	$(RVOBJCP) -O binary $(OUT)/worker_sat3.elf $(OUT)/worker_sat3.bin
	@ls -lh $(OUT)/worker_sat3.bin
	cp $(OUT)/worker_sat3.bin .
	$(RVGCC) $(UFLAGS) -Wl,--no-warn-rwx-segments getfactors_lanerun.c -o $(OUT)/getfactors_lanerun
	rm -f worker_sat3.bin
endif

clean:
	rm -rf $(OUT) worker_sat3.bin
