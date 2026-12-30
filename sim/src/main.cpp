#include "supercompute_fabric.hpp"
#include <cstdlib>

int main(int argc, char** argv) {
    uint32_t nodes = (argc > 1) ? static_cast<uint32_t>(std::stoul(argv[1])) : 4;
    uint32_t ctrls = (argc > 2) ? static_cast<uint32_t>(std::stoul(argv[2])) : 4;
    uint32_t clauses = (argc > 3) ? static_cast<uint32_t>(std::stoul(argv[3])) : 4194304;

    bsc::SupercomputeCluster cluster(nodes, ctrls);
    uint64_t max_cycles = cluster.run_distributed_3sat(clauses);
    cluster.print_telemetry(clauses, max_cycles);
    return 0;
}
