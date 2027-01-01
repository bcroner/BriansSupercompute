#!/usr/bin/env python3
"""Device tree for one of the die's clusters (spec 6.1 and 6.2).

    gen_dts.py host|dctrl NH RAM_MB [NUM_UNITS] > cluster.dts

Both clusters are the same hardware (rtl/die/die_cluster.sv): NH BriansRISCV
harts, RAM at 0x8000_0000, CLINT, PLIC (source 1 the console) and a 16550 at
0x1000_0000. The host cluster also has the PCIe root complex at 0x2000_0000 and
is the one that reaches the die fabric; both reach it, but only the host drives
it in the spec's division of work.

The die fabric windows (HBM, the unit control windows, the die information
window) are not memory and are not given to Linux as such: they are described
as nodes so user space can find them and map them through /dev/mem, the way the
unit's lanerun maps the lane registers.

swiotlb=noforce: nothing here DMAs, and the fabric windows sit above 4 GB, so
the kernel would otherwise carve bounce buffers out of cluster RAM.
"""
import sys

profile = sys.argv[1] if len(sys.argv) > 1 else "host"
nh = int(sys.argv[2]) if len(sys.argv) > 2 else 4
ram = (int(sys.argv[3]) if len(sys.argv) > 3 else 32) << 20
num_units = int(sys.argv[4]) if len(sys.argv) > 4 else 4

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

# the die fabric, as seen from a cluster (docs/die.md)
fabric = f"""
        die-info@30000000000 {{
            compatible = "bcroner,supercompute-die-info";
            reg = <0x300 0x00000000 0x0 0x1000>;
        }};

        unit-control@10000000000 {{
            compatible = "bcroner,supercompute-unit-control";
            reg = <0x100 0x00000000 0x{num_units:x} 0x00000000>;   /* unit u at + (u << 32) */
        }};

        die-hbm@4000000000 {{
            compatible = "bcroner,supercompute-die-hbm";
            reg = <0x40 0x00000000 0x10 0x00000000>;
        }};"""

pcie = """
        pcie-rc@20000000 {
            compatible = "bcroner,supercompute-pcie-rc";
            reg = <0x0 0x20000000 0x0 0x1000>;
        };"""

model = ("BriansSupercompute die, host cluster" if profile == "host"
         else "BriansSupercompute die, controller cluster")
nl_ = "\n"
print(f"""/dts-v1/;

/ {{
    #address-cells = <2>;
    #size-cells = <2>;
    compatible = "bcroner,brians-supercompute-{profile}";
    model = "{model}, {nh} harts";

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
        reg = <0x0 0x80000000 0x0 0x{ram:08x}>;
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
{pcie if profile == "host" else ""}{fabric}
    }};
}};""")
