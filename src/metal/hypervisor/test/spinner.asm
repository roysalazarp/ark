; A guest that never gives the CPU back: it turns interrupts off and loops
; forever. On a real machine nothing else would ever run. Here the
; hypervisor's own timer still makes it exit every millisecond, so the
; other guests keep their turns.
;
; A raw image, loaded at 0x10000 and started in 64-bit mode, like an Ark
; kernel. By default it asks for no app memory (so 2 MiB in all) and 10% of
; a core: all it should get. To test other sizes, build it with
;   nasm -D CPU_PERCENT=100 -D PERMANENT_MIB=500 -D TRANSIENT_MIB=0 ...

[bits 64]
[org 0x10000]

%ifndef CPU_PERCENT
  %define CPU_PERCENT 10
%endif
%ifndef PERMANENT_MIB
  %define PERMANENT_MIB 0
%endif
%ifndef TRANSIENT_MIB
  %define TRANSIENT_MIB 0
%endif

COM1 equ 0x3F8

start:
    jmp short main              ; Over the header.

; The Ark image header, as Ark OS's main.asm has it: 8 bytes in, "ARKIMAGE" and
; the address of what we ask for (an ArkAppResources: permanent and
; transient memory in bytes, then the CPU percent).
    times 8 - ($ - start) db 0
    db "ARKIMAGE"
    dq resources
resources:
    dq PERMANENT_MIB * 1024 * 1024, TRANSIENT_MIB * 1024 * 1024, CPU_PERCENT

main:
    mov rsi, message
    mov dx, COM1
.next:
    lodsb
    test al, al
    jz .spin
    out dx, al
    jmp .next
.spin:
    cli
    jmp .spin

message: db "spinner: looping forever with interrupts off", 10, 0
