; A guest that tries to read memory outside its own, to check that the
; hypervisor keeps guests apart. It says what it will do on the serial
; port, then reads at 512 MiB. Its memory ends at 130 MiB, so EPT has no
; entry there and the hypervisor stops it. If it ever gets past the read,
; it says so: the wall has a hole.
;
; A raw image, loaded at 0x10000 and started in 64-bit mode, like an Ark
; program. No app memory (so 2 MiB in all), 5% of a core.

[bits 64]
[org 0x10000]

COM1 equ 0x3F8
OUTSIDE equ 512 * 1024 * 1024

start:
    jmp short main              ; Over the header.

; The Ark image header, as Arkos's main.asm has it: 8 bytes in, "ARKIMAGE" and
; the address of what we ask for (an ArkAppResources: permanent and
; transient memory in bytes, then the CPU percent).
    times 8 - ($ - start) db 0
    db "ARKIMAGE"
    dq resources
resources:
    dq 0, 0, 5

main:
    mov rsi, trying_message
    call print
    mov rax, OUTSIDE
    mov rax, [rax]              ; The hypervisor should stop us here.
    mov rsi, got_through_message
    call print
.halt:
    cli
    hlt
    jmp .halt

; print(rsi = text ending in 0)
print:
    mov dx, COM1
.next:
    lodsb
    test al, al
    jz .done
    out dx, al
    jmp .next
.done:
    ret

trying_message: db "intruder: reading memory at 512 MiB, outside mine", 10, 0
got_through_message: db "intruder: I read it! The hypervisor let me through", 10, 0
