; The guests' images, built into the hypervisor for now. Each is a raw
; program with an Ark image header (see src/metal/arkos/main.asm),
; loaded at 0x10000 in its guest's memory, as boot.asm would load it.
; build_hypervisor.sh builds them into debug/hypervisor/ first.
;
; Each line: the image, its length, and how many guests to launch from it.
; The hypervisor launches them in order, as long as there's room for what each
; asks for (its app's ARK_APP_RESOURCES). The test set:
;   test app x3   Arkos with the test app: logs a line every second.
;                 1+1 MiB, 10% of a core each.
;   intruder      tries to read memory outside its own (test/intruder.asm):
;                 the hypervisor must stop it. 5%.
;   spinner       never gives the CPU back (test/spinner.asm): it must get
;                 its 10% and no more, and the others their turns.
;   real app x3   Arkos with the real app: 64+64 MiB, 25% each. The third
;                 asks for 25% when only 5% is left, so it isn't launched.

[bits 64]

global guest_images
global guest_image_count

section .rodata

align 8
guest_images:                   ; Address, length, copies.
    dq test_program, test_program_length, 3
    dq intruder_program, intruder_program_length, 1
    dq spinner_program, spinner_program_length, 1
    dq real_program, real_program_length, 3
GUEST_IMAGE_COUNT equ ($ - guest_images) / 24
guest_image_count: dq GUEST_IMAGE_COUNT

test_program: incbin "guest_test.bin"
test_program_length equ $ - test_program
real_program: incbin "guest_real.bin"
real_program_length equ $ - real_program
intruder_program: incbin "intruder.bin"
intruder_program_length equ $ - intruder_program
spinner_program: incbin "spinner.bin"
spinner_program_length equ $ - spinner_program
