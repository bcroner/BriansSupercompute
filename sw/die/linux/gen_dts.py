#!/usr/bin/env python3
"""Device tree for one of the die's clusters running Linux (spec 6.1, 7.5): the
host cluster or the die controllers.

    gen_dts.py NAME HARTS RAM_MB INITRD_START INITRD_END > cluster.dts

The cluster has NH BriansRISCV harts, its own RAM at 0x8000_0000, a CLINT and a
16550 UART; it has no PLIC, so the UART is polled. The die's windows (HBM,
unit control windows, die information, the PCIe registers) are not memory:
user space reaches them through /dev/mem (sw/die/linux/dl.h). The initramfs is
loaded by the testbench at INITRD_START, beside the kernel. The top page of
RAM is reserved for the tohost word that ends the run (dl_finish).

threads-max and swiotlb as for the unit (sw/unit/linux/gen_dts.py).
"""
import sys

name, nh, ram_mb = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
i0, i1 = int(sys.argv[4], 0), int(sys.argv[5], 0)
ram = ram_mb << 20
tohost = 0x80000000 + ram - 0x1000
cpus, clint = [], []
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
nl = "\n"
print(f"""/dts-v1/;

/ {{
    #address-cells = <2>;
    #size-cells = <2>;
    compatible = "bcroner,brians-supercompute-{name}";
    model = "BriansSupercompute die, {name} cluster, {nh} harts";

    chosen {{
        bootargs = "console=ttyS0 earlycon=sbi sysctl.kernel.threads-max=512 swiotlb=noforce";
        stdout-path = "/soc/serial@10000000";
        linux,initrd-start = <0x0 0x{i0:08x}>;
        linux,initrd-end = <0x0 0x{i1:08x}>;
    }};

    cpus {{
        #address-cells = <1>;
        #size-cells = <0>;
        timebase-frequency = <10000000>;
{nl.join(cpus)}
    }};

    memory@80000000 {{
        device_type = "memory";
        reg = <0x0 0x80000000 0x0 0x{ram:08x}>;
    }};

    reserved-memory {{
        #address-cells = <2>;
        #size-cells = <2>;
        ranges;
        tohost@{tohost:x} {{
            reg = <0x0 0x{tohost:08x} 0x0 0x1000>;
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

        serial@10000000 {{
            compatible = "ns16550a";
            reg = <0x0 0x10000000 0x0 0x100>;
            clock-frequency = <10000000>;
            current-speed = <115200>;
            reg-shift = <0>;
            reg-io-width = <1>;
        }};
    }};
}};""")
