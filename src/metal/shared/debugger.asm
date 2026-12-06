; wait_for_debugger(): what WAIT_FOR_DEBUGGER calls (see debugger.inc).
; Only in builds for debugging in VMware (-D VMWARE_DEBUG); otherwise this
; file is empty.

%ifdef VMWARE_DEBUG

global wait_for_debugger
global debugger_attached

section .text

; Prints "waiting for the debugger", then loops until the debugger sets
; debugger_attached.
wait_for_debugger:
    ; The serial port starts with 5-bit characters: set 8 (line control
    ; register). The program sets it up properly later.
    mov dx, 0x3F8 + 3
    mov al, 3
    out dx, al
    lea rsi, [rel waiting_message]
.next_character:
    mov dx, 0x3F8 + 5           ; The status register.
.busy:
    in al, dx
    test al, 0x20               ; Bit 5: ready for the next character.
    jz .busy
    lodsb
    test al, al
    jz .wait
    mov dx, 0x3F8               ; The data register.
    out dx, al
    jmp .next_character
.wait:
    pause
    cmp byte [rel debugger_attached], 0
    je .wait
    ret

section .rodata

waiting_message: db "waiting for the debugger", 10, 0

; In .data, which the program doesn't clear (unlike .bss), so it's 0 until
; the debugger writes 1.
section .data

debugger_attached: db 0

%endif
