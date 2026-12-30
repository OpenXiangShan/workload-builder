.section .text
.global _start
_start:
    csrsi 0x744, 8       # Enable interrupts after reset (mnstatus.NMIE).
    csrr a0, mhartid
    li a1, 0x80200000    # workload-builder DTB
    li t0, 0x80100000    # OpenSBI fw_jump
    jr t0
