#pragma once
#include <cstdint>
#include <vector>
#include <string>

namespace bsc {

// Multipurpose many-core chip fabric targeting bcroner/getfactors 3SAT parallelization
constexpr uint32_t MAX_HBM_CONTROLLERS = 17;
constexpr uint32_t LANES_PER_CONTROLLER = 16;
constexpr uint32_t DEFAULT_CHOPS = 8; // 2^8 = 256-way getfactors search-space partitioning
constexpr uint64_t SPARSE_SECTION_BYTES = 1ULL << 27; // 128 MiB SPARSEMEM section

struct HbmChannelStats {
    uint64_t read_bursts{0};
    uint64_t clause_streams{0};
    uint64_t bank_conflicts{0};
    uint64_t remote_hops{0};
};

class HbmSparseMemController {
public:
    explicit HbmSparseMemController(uint32_t ctrl_id, uint32_t lanes = LANES_PER_CONTROLLER);
    void map_sparse_section(uint64_t pfn_base, uint32_t numa_node);
    uint64_t stream_3sat_clauses(uint64_t start_addr, uint32_t clause_count, uint32_t node_hops = 0);
    const HbmChannelStats& stats() const { return stats_; }
    uint32_t id() const { return ctrl_id_; }

private:
    uint32_t ctrl_id_;
    uint32_t lanes_;
    std::vector<uint64_t> mapped_pfns_;
    HbmChannelStats stats_{};
};

class SupercomputeCluster {
public:
    SupercomputeCluster(uint32_t nodes, uint32_t ctrls_per_node);
    uint64_t run_distributed_3sat(uint32_t total_clauses);
    void print_telemetry(uint32_t total_clauses, uint64_t max_cycles) const;

private:
    uint32_t nodes_;
    uint32_t ctrls_per_node_;
    std::vector<HbmSparseMemController> controllers_;
};

} // namespace bsc
