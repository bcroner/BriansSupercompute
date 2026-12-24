#!/usr/bin/env python3
"""Device tree for a BriansSupercompute unit: NL + 1 controllers, 8 MB unit RAM.

    gen_dts.py NL > unit.dts

The top of RAM holds, below OpenSBI's copy of this tree (0x807F0000), a
64 KB region for lane jobs (0x807E0000), reserved with no-map so Linux never
uses it; user space reaches it and the lane registers through /dev/mem.
"""
import sys

nl = int(sys.argv[1]) if len(sys.argv) > 1 else 2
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
        bootargs = "console=ttyS0 earlycon=sbi sysctl.kernel.threads-max=512";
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

    reserved-memory {{
        #address-cells = <2>;
        #size-cells = <2>;
        ranges;
        lane_jobs: lane-jobs@807e0000 {{
            reg = <0x0 0x807e0000 0x0 0x10000>;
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
    }};
}};""")
