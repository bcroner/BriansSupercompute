#include <stddef.h>
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define MAX_LANES        16
#define WORKERS_PER_LANE 16
#define TOTAL_WORKERS    (MAX_LANES * WORKERS_PER_LANE)

#define DEFAULT_LANE_MMIO_BASE 0x20000000ULL
#define LANE_MMIO_STRIDE       0x00010000ULL
#define DEFAULT_HBM_WORK_BASE  0x108000000ULL

#define REG_LANE_CTRL      0x00
#define REG_LANE_STATUS    0x08
#define REG_LANE_CODE_ADDR 0x10
#define REG_LANE_ARG_ADDR  0x18
#define REG_LANE_DOORBELL  0x20

typedef struct __attribute__((packed)) {
    int16_t lit[3];
    int16_t pad;
} sat3_clause_t;

typedef struct __attribute__((aligned(64))) {
    uint64_t clause_paddr;
    uint32_t num_vars;
    uint32_t num_clauses;
    uint64_t assign_mask;
    uint32_t worker_id;
    uint32_t sat_result;
    uint32_t clauses_passed;
    uint32_t doorbell_magic;
} worker_job_t;

typedef struct {
    sat3_clause_t clauses[256];
    worker_job_t  jobs[TOTAL_WORKERS];
} hbm_sat_arena_t;

typedef struct {
    int                lane_id;
    int                cpu_hart;
    uint64_t           lane_mmio_phys;
    uint64_t           hbm_arena_phys;
    hbm_sat_arena_t   *arena_virt;
    volatile uint64_t *lane_regs;
    int                lane_ok;
} lane_ctx_t;

static inline uint32_t eval_clause_host(const sat3_clause_t *c, uint64_t assign) {
    for (int k = 0; k < 3; k++) {
        int16_t lit = c->lit[k];
        if (lit == 0) continue;
        uint32_t var = (uint32_t)(lit > 0 ? lit - 1 : -lit - 1);
        uint32_t val = (uint32_t)((assign >> (var & 63U)) & 1ULL);
        if ((lit > 0 && val == 1U) || (lit < 0 && val == 0U)) return 1U;
    }
    return 0U;
}

void sat3_worker_entry(worker_job_t *job, const sat3_clause_t *clauses) {
    uint32_t passed = 0;
    for (uint32_t i = 0; i < job->num_clauses; i++) {
        passed += eval_clause_host(&clauses[i], job->assign_mask);
    }
    job->clauses_passed = passed;
    job->sat_result     = (passed == job->num_clauses) ? 1U : 0U;
    __sync_synchronize();
    job->doorbell_magic = 0x5A730000U | job->worker_id;
}

#ifdef __linux__
static void *lane_controller_thread(void *arg) {
    lane_ctx_t *ctx = (lane_ctx_t *)arg;

    cpu_set_t cpuset;
    CPU_ZERO(&cpuset);
    CPU_SET(ctx->cpu_hart, &cpuset);
    pthread_setaffinity_np(pthread_self(), sizeof(cpuset), &cpuset);

    uint64_t jobs_phys = ctx->hbm_arena_phys + offsetof(hbm_sat_arena_t, jobs) +
                         (uint64_t)(ctx->lane_id * WORKERS_PER_LANE) * sizeof(worker_job_t);

    ctx->lane_regs[REG_LANE_ARG_ADDR / 8]  = jobs_phys;
    ctx->lane_regs[REG_LANE_DOORBELL / 8]  = 0ULL;
    __sync_synchronize();
    ctx->lane_regs[REG_LANE_CTRL / 8]      = 1ULL;

    uint64_t spins = 0;
    while ((ctx->lane_regs[REG_LANE_STATUS / 8] & 0x2ULL) == 0ULL) {
        if (++spins > 50000000ULL) {
            fprintf(stderr, "[lane %d] TIMEOUT waiting for workers\n", ctx->lane_id);
            ctx->lane_ok = 0;
            return NULL;
        }
    }

    int verified = 0;
    for (int w = 0; w < WORKERS_PER_LANE; w++) {
        int wid = ctx->lane_id * WORKERS_PER_LANE + w;
        worker_job_t *j = &ctx->arena_virt->jobs[wid];
        uint32_t expect_magic = 0x5A730000U | (uint32_t)wid;
        if (j->doorbell_magic == expect_magic && j->clauses_passed <= j->num_clauses) {
            verified++;
        }
    }

    ctx->lane_ok = (verified == WORKERS_PER_LANE);
    return NULL;
}
#endif

int main(int argc, char **argv) {
    int num_lanes   = (argc > 1) ? atoi(argv[1]) : 16;
    int num_vars    = (argc > 2) ? atoi(argv[2]) : 20;
    int num_clauses = (argc > 3) ? atoi(argv[3]) : 64;
    int dry_run     = (argc > 4 && strcmp(argv[4], "--dry-run") == 0);

    if (num_lanes < 1 || num_lanes > MAX_LANES) num_lanes = MAX_LANES;
    if (num_clauses > 256) num_clauses = 256;

    printf("sat3_lanerun: lanes=%d workers=%d vars=%d clauses=%d mode=%s\n",
           num_lanes, num_lanes * WORKERS_PER_LANE, num_vars, num_clauses,
           dry_run ? "host-dry-run" : "hbm-hardware");

    hbm_sat_arena_t *arena = NULL;
    void *mmio_map = NULL;
    int mem_fd = -1;

    if (dry_run) {
        arena = aligned_alloc(64, sizeof(hbm_sat_arena_t));
        memset(arena, 0, sizeof(*arena));
    } else {
        mem_fd = open("/dev/mem", O_RDWR | O_SYNC);
        if (mem_fd < 0) {
            perror("open /dev/mem");
            return 1;
        }
        arena = mmap(NULL, sizeof(hbm_sat_arena_t), PROT_READ | PROT_WRITE,
                     MAP_SHARED, mem_fd, DEFAULT_HBM_WORK_BASE);
        mmio_map = mmap(NULL, MAX_LANES * LANE_MMIO_STRIDE, PROT_READ | PROT_WRITE,
                        MAP_SHARED, mem_fd, DEFAULT_LANE_MMIO_BASE);
        if (arena == MAP_FAILED || mmio_map == MAP_FAILED) {
            perror("mmap HBM/MMIO");
            return 1;
        }
        memset(arena, 0, sizeof(*arena));
    }

    const uint64_t secret_sat = 0xA5A55ULL & ((1ULL << num_vars) - 1ULL);
    for (int c = 0; c < num_clauses; c++) {
        int v0 = (c % num_vars) + 1;
        int v1 = ((c * 3 + 1) % num_vars) + 1;
        int v2 = ((c * 7 + 2) % num_vars) + 1;
        arena->clauses[c].lit[0] = (int16_t)(((secret_sat >> (v0 - 1)) & 1ULL) ? v0 : -v0);
        arena->clauses[c].lit[1] = (int16_t)(-((c & 1) ? v1 : -v1));
        arena->clauses[c].lit[2] = (int16_t)(((c & 2) ? v2 : -v2));
        arena->clauses[c].pad    = 0;
    }

    int target_worker = (num_lanes * WORKERS_PER_LANE > 137) ? 137 : (num_lanes * WORKERS_PER_LANE - 1);
    for (int wid = 0; wid < num_lanes * WORKERS_PER_LANE; wid++) {
        worker_job_t *j = &arena->jobs[wid];
        j->clause_paddr   = DEFAULT_HBM_WORK_BASE + offsetof(hbm_sat_arena_t, clauses);
        j->num_vars       = (uint32_t)num_vars;
        j->num_clauses    = (uint32_t)num_clauses;
        j->assign_mask    = (wid == target_worker) ? secret_sat : ((uint64_t)wid * 0x9E3779B9ULL) ^ 0x5555ULL;
        j->worker_id      = (uint32_t)wid;
        j->sat_result     = 0;
        j->clauses_passed = 0;
        j->doorbell_magic = 0;
    }

    if (dry_run) {
        for (int wid = 0; wid < num_lanes * WORKERS_PER_LANE; wid++) {
            sat3_worker_entry(&arena->jobs[wid], arena->clauses);
        }
    } else {
#ifdef __linux__
        pthread_t threads[MAX_LANES];
        lane_ctx_t ctx[MAX_LANES];
        long online_cpus = sysconf(_SC_NPROCESSORS_ONLN);

        for (int l = 0; l < num_lanes; l++) {
            ctx[l].lane_id        = l;
            ctx[l].cpu_hart       = (int)((l + 1) % online_cpus);
            ctx[l].lane_mmio_phys = DEFAULT_LANE_MMIO_BASE + (uint64_t)l * LANE_MMIO_STRIDE;
            ctx[l].hbm_arena_phys = DEFAULT_HBM_WORK_BASE;
            ctx[l].arena_virt     = arena;
            ctx[l].lane_regs      = (volatile uint64_t *)((uint8_t *)mmio_map + l * LANE_MMIO_STRIDE);
            ctx[l].lane_ok        = 0;
            pthread_create(&threads[l], NULL, lane_controller_thread, &ctx[l]);
        }
        for (int l = 0; l < num_lanes; l++) {
            pthread_join(threads[l], NULL);
        }
#else
        fprintf(stderr, "Hardware /dev/mem mode requires Linux target\n");
        return 1;
#endif
    }

    int ok_workers = 0;
    int sat_hits   = 0;
    uint64_t sat_witness = 0;
    for (int wid = 0; wid < num_lanes * WORKERS_PER_LANE; wid++) {
        worker_job_t *j = &arena->jobs[wid];
        if (j->doorbell_magic == (0x5A730000U | (uint32_t)wid)) ok_workers++;
        if (j->sat_result == 1U) {
            sat_hits++;
            sat_witness = j->assign_mask;
        }
    }

    printf("RESULT: verified_workers=%d/%d sat_hits=%d witness=0x%llx\n",
           ok_workers, num_lanes * WORKERS_PER_LANE, sat_hits, (unsigned long long)sat_witness);

    return (ok_workers == num_lanes * WORKERS_PER_LANE && sat_hits >= 1) ? 0 : 1;
}
