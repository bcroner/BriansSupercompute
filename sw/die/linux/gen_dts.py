#!/usr/bin/env python3
"""Device tree for one of the die's clusters running Linux (spec 6.1, 7.5): the
host cluster or the die controllers.

    gen_dts.py host|dctrl HARTS RAM_MB [INITRD_START INITRD_END] > cluster.dts

The cluster has NH BriansRISCV harts, its own RAM at 0x8000_0000, a CLINT, a
PLIC, a 16550 UART and a finisher (power off). The die's windows (HBM, unit
control windows, die information) and, on the host, the PCIe root complex
belong to the drivers (driver/bsc_die.c, pcie_rc/brians_pcie_rc.c). The die controllers watch their
units by polling, so their node has no interrupt. With INITRD_START the
initramfs is loaded there by the testbench, beside the kernel (build-job.sh);
without it, it is in the kernel image (build.sh).

threads-max and swiotlb as for the unit (sw/unit/linux/gen_dts.py).

With BSC_ROOT=OFFSET,BYTES in the environment the host's root file system is an
image in die HBM (build-distro.sh): a pmem-region node over that part of the HBM
window, which Linux's own driver turns into /dev/pmem0, and root= on the
command line. BSC_INIT names the init to run from it.
"""
import os
import sys

name, nh, ram_mb = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
initrd = ""
if len(sys.argv) > 5:
    initrd = f"""
        linux,initrd-start = <0x0 0x{int(sys.argv[4], 0):08x}>;
        linux,initrd-end = <0x0 0x{int(sys.argv[5], 0):08x}>;"""
ram = ram_mb << 20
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
irq = """
            interrupts = <2>;""" if name == "host" else ""
pcie = """
        pcie-rc@20000000 {
            compatible = "bcroner,supercompute-pcie-rc";
            reg = <0x0 0x20000000 0x0 0x1000>;
            interrupts = <3>;
        };
""" if name == "host" else ""
rootfs, rootargs = "", ""
if os.environ.get("BSC_ROOT"):
    off, size = (int(x, 0) for x in os.environ["BSC_ROOT"].split(","))
    base = 0x4000000000 + off
    rootfs = f"""
    pmem@{base:x} {{
        compatible = "pmem-region";
        reg = <0x{base >> 32:x} 0x{base & 0xffffffff:08x} 0x{size >> 32:x} 0x{size & 0xffffffff:08x}>;
        volatile;
    }};
"""
    rootargs = " root=/dev/pmem0 ro rootfstype=squashfs rootwait init=" + os.environ.get("BSC_INIT", "/sbin/init")
nl = "\n"
print(f"""/dts-v1/;

/ {{
    #address-cells = <2>;
    #size-cells = <2>;
    compatible = "bcroner,brians-supercompute-{name}";
    model = "BriansSupercompute die, {name} cluster, {nh} harts";

    chosen {{
        bootargs = "console=ttyS0 earlycon=sbi swiotlb=noforce{"" if rootargs else " sysctl.kernel.threads-max=512"}{rootargs}";
        stdout-path = "/soc/serial@10000000";{initrd}
    }};

    cpus {{
        #address-cells = <1>;
        #size-cells = <0>;
        timebase-frequency = <10000000>;
{nl.join(cpus)}
    }};

{rootfs}    memory@80000000 {{
        device_type = "memory";
        reg = <0x0 0x80000000 0x0 0x{ram:08x}>;
    }};

    poweroff {{
        compatible = "syscon-poweroff";
        regmap = <&finisher>;
        offset = <0>;
        value = <0x5555>;
    }};

    soc {{
        #address-cells = <2>;
        #size-cells = <2>;
        compatible = "simple-bus";
        interrupt-parent = <&plic>;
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
            interrupts = <1>;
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

        finisher: finisher@100000 {{
            compatible = "sifive,test0", "syscon";
            reg = <0x0 0x00100000 0x0 0x1000>;
        }};

        units@4000000000 {{
            compatible = "bcroner,supercompute-units";
            reg = <0x40 0x0 0x10 0x0>, <0x100 0x0 0x100 0x0>, <0x200 0x0 0x0 0x1000>, <0x300 0x0 0x0 0x1000>;
            reg-names = "hbm", "units", "broadcast", "info";{irq}
        }};
{pcie}    }};
}};""")
