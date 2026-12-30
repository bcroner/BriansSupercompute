#include "supercompute_fabric.hpp"
#include <algorithm>
#include <iostream>
#include <iomanip>

namespace bsc {

HbmSparseMemController::HbmSparseMemController(uint32_t ctrl_id, uint32_t lanes)
    : ctrl_id_(ctrl_id), lanes_(lanes) {}

void HbmSparseMemController::map_sparse_section(uint64_t pfn_base, uint32_t /*numa_node*/) {
    mapped_pfns_.push_back(pfn_base);
}

uint64_t HbmSparseMemController::stream_3sat_clauses(uint64_t start_addr, uint32_t clause_count, uint32_t node_hops) {
    constexpr uint32_t clauses_per_burst = 16; // 512-bit burst = 16 x 32-bit packed 3SAT clauses
    uint64_t bursts = (clause_count + clauses_per_burst - 1) / clauses_per_burst;
    uint64_t local_cycles = (bursts + lanes_ - 1) / lanes_;
    uint64_t conflicts = ((start_addr >> 6) % (ctrl_id_ + 2) == 0) ? (local_cycles / 16) : 0;
    uint64_t hop_penalty = static_cast<uint64_t>(node_hops) * 18ULL;

    stats_.read_bursts += bursts;
    stats_.clause_streams += clause_count;
    stats_.bank_conflicts += conflicts;
    stats_.remote_hops += node_hops;

    return local_cycles + conflicts + hop_penalty;
}

SupercomputeCluster::SupercomputeCluster(uint32_t nodes, uint32_t ctrls_per_node)
    : nodes_(nodes), ctrls_per_node_(ctrls_per_node) {
    uint32_t total = nodes_ * ctrls_per_node_;
    controllers_.reserve(total);
    for (uint32_t i = 0; i < total; ++i) {
        controllers_.emplace_back(i, LANES_PER_CONTROLLER);
        controllers_.back().map_sparse_section(0x100000ULL + i * 0x8000ULL, i / ctrls_per_node_);
    }
}

uint64_t SupercomputeCluster::run_distributed_3sat(uint32_t total_clauses) {
    uint32_t total_ctrls = static_cast<uint32_t>(controllers_.size());
    uint32_t base_batch = total_clauses / total_ctrls;
    uint32_t rem = total_clauses % total_ctrls;
    uint64_t max_cycles = 0;

    for (uint32_t i = 0; i < total_ctrls; ++i) {
        uint32_t node_id = i / ctrls_per_node_;
        uint32_t batch = base_batch + (i < rem ? 1 : 0);
        uint64_t cycles = controllers_[i].stream_3sat_clauses(0x100000000ULL + i * 0x1000ULL, batch, node_id);
        max_cycles = std::max(max_cycles, cycles);
    }
    return max_cycles;
}

void SupercomputeCluster::print_telemetry(uint32_t total_clauses, uint64_t max_cycles) const {
    uint32_t total_workers = static_cast<uint32_t>(controllers_.size()) * LANES_PER_CONTROLLER;
    std::cout << "=== BriansSupercompute: Multipurpose Many-Core Chip (bcroner/getfactors 3SAT Engine) ===\n";
    std::cout << "Nodes: " << nodes_ << " | Controllers/Node: " << ctrls_per_node_
              << " | Active RISC-V/3SAT Cores: " << total_workers
              << " (chops=" << DEFAULT_CHOPS << ")\n\n";

    for (size_t i = 0; i < controllers_.size(); ++i) {
        const auto& st = controllers_[i].stats();
        std::cout << "  [Node-" << (i / ctrls_per_node_) << " | HBM-" << std::setw(2) << i << "] "
                  << "Clauses: " << std::setw(8) << st.clause_streams
                  << " | 512b Bursts: " << std::setw(6) << st.read_bursts
                  << " | Conflicts: " << std::setw(4) << st.bank_conflicts << "\n";
    }

    double cpc = max_cycles > 0 ? static_cast<double>(total_clauses) / static_cast<double>(max_cycles) : 0.0;
    std::cout << "\nCluster Max Latency: " << max_cycles << " cycles ("
              << std::fixed << std::setprecision(2) << cpc << " clauses/cycle)\n";
}

} // namespace bsc
