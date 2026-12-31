# The host's payload: the unit controller and worker programs and the instance.
    .section .rodata
    .balign 8
    .globl unit_ctrl_bin, unit_ctrl_end
unit_ctrl_bin: .incbin "unit_ctrl.bin"
unit_ctrl_end:
    .balign 8
    .globl worker_bin, worker_end
worker_bin: .incbin "worker_sat3.bin"
worker_end:
    .balign 8
    .globl instance_bin, instance_end
instance_bin: .incbin "instance.bin"
instance_end:
