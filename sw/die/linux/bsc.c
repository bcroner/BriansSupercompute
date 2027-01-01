// SPDX-License-Identifier: AGPL-3.0-or-later
// bsc: the units, from the host's shell (spec 7.5). A thin command over
// /dev/bsc (driver/bsc_die.h).
//
//   bsc info                      the die's shape
//   bsc clock UNIT|all DIV        start a unit's clock at the reference / (DIV + 1)
//   bsc load UNIT|all FILE [ADDR] put FILE in a stopped unit's RAM (default 0x80000000)
//   bsc start UNIT [MBOX]         release it from reset
//   bsc stop UNIT|all             hold it in reset
//   bsc status UNIT
//   bsc net UNIT                  make bsc<UNIT>, the host's end of that unit's network
//   bsc console                   print what units print, a line at a time, as "unitN: ..."
//   bsc type UNIT TEXT            type TEXT and a newline on a unit's console
//   bsc boot UNIT FILE            clock, load, net, start: a unit's Linux from the host
//
// A unit's clock comes first: its RAM is loaded on its own clock, and a unit
// starts with that clock stopped.
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include "driver/bsc_die.h"

static int fd;
static unsigned unit_arg(const char* s) { return strcmp(s, "all") ? (unsigned)strtoul(s, 0, 0) : BSC_ALL; }
static void need(int ok, const char* what) { if (!ok) { perror(what); exit(1); } }

static void do_clock(unsigned u, unsigned div) {
    struct bsc_clock c = {u, div, 0};
    need(ioctl(fd, BSC_IOC_CLOCK, &c) == 0, "bsc: clock");
}
static void do_load(unsigned u, const char* file, unsigned long long addr) {
    FILE* f = fopen(file, "rb");
    need(f != 0, file);
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    rewind(f);
    char* b = calloc(1, (size_t)n + 8);
    need(b && fread(b, 1, (size_t)n, f) == (size_t)n, file);
    fclose(f);
    struct bsc_load l = {u, 0, addr, (unsigned long long)(unsigned long)b, (unsigned long long)n};
    need(ioctl(fd, BSC_IOC_LOAD, &l) == 0, "bsc: load");
    printf("bsc: %ld bytes of %s at 0x%llx\n", n, file, addr);
    free(b);
}
static void do_net(unsigned u) { need(ioctl(fd, BSC_IOC_NET, &u) == 0, "bsc: net"); }
static void do_start(unsigned u, unsigned long long mbox) {
    struct bsc_start s = {u, 0, mbox};
    need(ioctl(fd, BSC_IOC_START, &s) == 0, "bsc: start");
}

int main(int argc, char** argv) {
    setvbuf(stdout, 0, _IOLBF, 0);
    if (argc < 2) { fprintf(stderr, "bsc info|clock|load|start|stop|status|net|console|type|boot ...\n"); return 2; }
    fd = open("/dev/bsc", O_RDWR);
    need(fd >= 0, "/dev/bsc");
    const char* c = argv[1];
    if (!strcmp(c, "info")) {
        struct bsc_info i;
        need(ioctl(fd, BSC_IOC_INFO, &i) == 0, "bsc: info");
        printf("%llu units of %llu lanes, mega-lanes of %llu; partitions of %llu MB from HBM 0x%llx\n",
               i.units, i.lanes, i.row_units, i.part_bytes >> 20, i.part_base);
    } else if (!strcmp(c, "clock") && argc >= 4) {
        do_clock(unit_arg(argv[2]), (unsigned)strtoul(argv[3], 0, 0));
    } else if (!strcmp(c, "load") && argc >= 4) {
        do_load(unit_arg(argv[2]), argv[3], argc > 4 ? strtoull(argv[4], 0, 0) : 0x80000000ULL);
    } else if (!strcmp(c, "start") && argc >= 3) {
        do_start(unit_arg(argv[2]), argc > 3 ? strtoull(argv[3], 0, 0) : 0);
    } else if (!strcmp(c, "stop") && argc >= 3) {
        unsigned u = unit_arg(argv[2]);
        need(ioctl(fd, BSC_IOC_STOP, &u) == 0, "bsc: stop");
    } else if (!strcmp(c, "status") && argc >= 3) {
        struct bsc_status s = {unit_arg(argv[2])};
        need(ioctl(fd, BSC_IOC_STATUS, &s) == 0, "bsc: status");
        printf("unit %u: %s%s exit 0x%llx mbox 0x%llx\n", s.unit, s.running ? "running" : "stopped",
               s.exited ? ", exited" : "", s.exit_val, s.mbox);
    } else if (!strcmp(c, "net") && argc >= 3) {
        do_net(unit_arg(argv[2]));
    } else if (!strcmp(c, "boot") && argc >= 4) {
        unsigned u = unit_arg(argv[2]);
        do_clock(u, 0);
        do_load(u, argv[3], 0x80000000ULL);
        do_net(u);
        do_start(u, 0);
        printf("bsc: unit %u started\n", u);
    } else if (!strcmp(c, "type") && argc >= 4) {
        unsigned u = unit_arg(argv[2]);
        for (const char* p = argv[3]; ; p++) {
            struct bsc_putc pc = {u, (unsigned)(*p ? *p : '\n')};
            need(ioctl(fd, BSC_IOC_PUTC, &pc) == 0, "bsc: type");
            usleep(20000);                  // the unit's UART takes them one at a time
            if (!*p) break;
        }
    } else if (!strcmp(c, "console")) {
        static char line[256][200];
        static unsigned char n[256];
        struct bsc_char r[64];
        for (;;) {
            long k = read(fd, r, sizeof r);
            if (k <= 0) break;
            for (long i = 0; i < k / (long)sizeof r[0]; i++) {
                unsigned u = r[i].unit;
                char ch = (char)r[i].c;
                if (ch == '\r') continue;
                if (ch == '\n' || n[u] == sizeof line[u] - 1) {
                    line[u][n[u]] = 0;
                    printf("unit%u: %s\n", u, line[u]);
                    n[u] = 0;
                    if (ch == '\n') continue;
                }
                line[u][n[u]++] = ch;
            }
        }
    } else {
        fprintf(stderr, "bsc: what is \"%s\"?\n", c);
        return 2;
    }
    return 0;
}
