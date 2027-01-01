#!/usr/bin/env python3
"""Device tree for a BriansSupercompute unit: NL + 1 controllers, 8 MB unit RAM
and the unit's HBM partition (255 MB on the die).

    gen_dts.py NL [HBM_MB] > unit.dts

Linux gets both as memory: the kernel image sits in the 8 MB, and memblock
allocates top-down, so most of what the kernel and user space allocate lands
in HBM. The top 64 KB of HBM is reserved (no-map) for lane jobs; user space
reaches it and the lane registers through /dev/mem. The 128 KB below that is
reserved for the unit's network rings, which the unit and the host both reach
through the die (the bscnet node: the unit's die registers, the die's HBM
window, and the die's interrupt, PLIC source 30).

threads-max: the kernel sizes it from RAM; in 8 MB alone it came to about 30,
fewer than the kernel threads of three CPUs. It is set on the command line.
swiotlb=noforce: with memory above 4 GB the kernel would otherwise carve DMA
bounce buffers out of the only memory below 4 GB, the 8 MB (nothing here DMAs).
"""
import sys

nl = int(sys.argv[1]) if len(sys.argv) > 1 else 2
hbm = (int(sys.argv[2]) if len(sys.argv) > 2 else 256) << 20
job = 0x100000000 + hbm - 0x10000
net = job - 0x20000          # the network's rings (sw/die/linux/driver/bscnet.h), below the lane jobs
nh = nl + 1
cpus, clint, plic = [], [], []
for h in range(nh):
    cpus.append(f"""        cpu{h}: cpu@{h} {{
            device_type = "cpu";
            reg = <{h}>;
            status = "okay";
            compatible = "bcroner,brians-mclass", "riscv";
            riscv,isa = "rv64imafdc_zicsr_zifencei_zicntr";
            riscv,isa-base = "rv64i";
            riscv,isa-extensions = "i", "m", "a", "f", "d", "c", "zicsr", "zifencei", "zicntr";
            mmu-type = "riscv,sv39";
            cpu{h}_intc: interrupt-controller {{
                #interrupt-cells = <1>;
                interrupt-controller;
                compatible = "riscv,cpu-intc";
            }};
        }};""")
    clint.append(f"&cpu{h}_intc 3 &cpu{h}_intc 7")
    plic.append(f"&cpu{h}_intc 11 &cpu{h}_intc 9")
lanes = "\n".join(f"""        lane@{0x20000000 + (k << 20):x} {{
            compatible = "bcroner,supercompute-lane";
            reg = <0x0 0x{0x20000000 + (k << 20):08x} 0x0 0x1000>;
            interrupt-parent = <&plic>;
            interrupts = <{2 + k}>;
        }};""" for k in range(nl))
nl_ = "\n"
print(f"""/dts-v1/;

/ {{
    #address-cells = <2>;
    #size-cells = <2>;
    compatible = "bcroner,brians-supercompute-unit";
    model = "BriansSupercompute unit, {nl} lanes";

    chosen {{
        bootargs = "console=ttyS0 earlycon=sbi sysctl.kernel.threads-max=512 swiotlb=noforce";
        stdout-path = "/soc/serial@10000000";
    }};

    cpus {{
        #address-cells = <1>;
        #size-cells = <0>;
        timebase-frequency = <10000000>;
{nl_.join(cpus)}
    }};

    memory@80000000 {{
        device_type = "memory";
        reg = <0x0 0x80000000 0x0 0x00800000>;
    }};

    memory@100000000 {{
        device_type = "memory";
        reg = <0x1 0x00000000 0x0 0x{hbm:08x}>;
    }};

    reserved-memory {{
        #address-cells = <2>;
        #size-cells = <2>;
        ranges;
        lane_jobs: lane-jobs@{job:x} {{
            reg = <0x{job >> 32:x} 0x{job & 0xffffffff:08x} 0x0 0x10000>;
            no-map;
        }};
        net_rings: net-rings@{net:x} {{
            reg = <0x{net >> 32:x} 0x{net & 0xffffffff:08x} 0x0 0x20000>;
            no-map;
        }};
    }};

    soc {{
        #address-cells = <2>;
        #size-cells = <2>;
        compatible = "simple-bus";
        ranges;

        clint@2000000 {{
            compatible = "sifive,clint0", "riscv,clint0";
            reg = <0x0 0x02000000 0x0 0x10000>;
            interrupts-extended = <{' '.join(clint)}>;
        }};

        plic: interrupt-controller@c000000 {{
            compatible = "sifive,plic-1.0.0", "riscv,plic0";
            reg = <0x0 0x0c000000 0x0 0x4000000>;
            #address-cells = <0>;
            #interrupt-cells = <1>;
            interrupt-controller;
            riscv,ndev = <31>;
            interrupts-extended = <{' '.join(plic)}>;
        }};

        serial@10000000 {{
            compatible = "ns16550a";
            reg = <0x0 0x10000000 0x0 0x100>;
            clock-frequency = <10000000>;
            current-speed = <115200>;
            reg-shift = <0>;
            reg-io-width = <1>;
            interrupt-parent = <&plic>;
            interrupts = <1>;
        }};

{lanes}

        bscnet@7f00000000 {{
            compatible = "bcroner,supercompute-unit-net";
            reg = <0x7f 0x00000000 0x0 0x1000>, <0x40 0x00000000 0x3f 0x00000000>;
            reg-names = "regs", "hbm";
            interrupt-parent = <&plic>;
            interrupts = <30>;
        }};
    }};
}};""")
