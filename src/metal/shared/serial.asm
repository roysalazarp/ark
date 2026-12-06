; The serial port (COM1): the simplest way to get text out of the machine.
; QEMU shows it in the terminal, and clouds show it in their "serial console".
;
; All functions follow the System V calling convention (see arkos/main.asm),
; so C could call them too.

[bits 64]

COM1 equ 0x3F8

; Register offsets from COM1.
SERIAL_DATA        equ 0        ; Write a byte to send it.
SERIAL_IRQ_ENABLE  equ 1
SERIAL_FIFO        equ 2
SERIAL_LINE_CTRL   equ 3
SERIAL_MODEM_CTRL  equ 4
SERIAL_LINE_STATUS equ 5
SERIAL_TX_EMPTY    equ 0x20     ; Line status bit: ready for the next byte.

global serial_init
global serial_write
global serial_write_cstr
global serial_write_hex
global serial_newline
global platform_log

section .text

; serial_init(): set the port to 115200 baud, 8 bits, no parity, 1 stop bit.
serial_init:
    mov dx, COM1 + SERIAL_IRQ_ENABLE
    mov al, 0x00                ; No interrupts, we poll.
    out dx, al
    mov dx, COM1 + SERIAL_LINE_CTRL
    mov al, 0x80                ; The next two writes set the speed.
    out dx, al
    mov dx, COM1 + 0
    mov al, 0x01                ; Divisor 1 = 115200 baud...
    out dx, al
    mov dx, COM1 + 1
    mov al, 0x00                ; ...(high byte).
    out dx, al
    mov dx, COM1 + SERIAL_LINE_CTRL
    mov al, 0x03                ; 8 bits, no parity, 1 stop bit.
    out dx, al
    mov dx, COM1 + SERIAL_FIFO
    mov al, 0xC7                ; Turn on and clear the buffers.
    out dx, al
    mov dx, COM1 + SERIAL_MODEM_CTRL
    mov al, 0x03                ; Tell the other side we're ready.
    out dx, al
    ret

; serial_write(rdi = text, rsi = length)
serial_write:
    test rsi, rsi
    jz .done
.next:
    mov dx, COM1 + SERIAL_LINE_STATUS
.wait:                          ; Wait until the port can take another byte.
    in al, dx
    test al, SERIAL_TX_EMPTY
    jz .wait
    mov dx, COM1 + SERIAL_DATA
    mov al, [rdi]
    out dx, al
    inc rdi
    dec rsi
    jnz .next
.done:
    ret

; serial_write_cstr(rdi = text ending in a 0 byte)
serial_write_cstr:
    mov rsi, rdi
.find_end:                      ; rsi = address of the 0 byte.
    cmp byte [rsi], 0
    je .found_end
    inc rsi
    jmp .find_end
.found_end:
    sub rsi, rdi                ; length = end - start
    jmp serial_write            ; serial_write's ret returns to our caller.

; serial_write_hex(rdi = value): prints it as 16 hex digits, like 000000000009FC00.
serial_write_hex:
    sub rsp, 16                 ; Room for the 16 digits, on the stack.
    mov rcx, 16                 ; Fill them from the last one (lowest 4 bits).
.next_digit:
    mov rax, rdi
    and eax, 0xF                ; The lowest 4 bits: one hex digit, 0 to 15.
    mov al, [hex_digits + rax]
    mov [rsp + rcx - 1], al
    shr rdi, 4                  ; Next 4 bits.
    dec rcx
    jnz .next_digit
    mov rdi, rsp
    mov rsi, 16
    call serial_write
    add rsp, 16
    ret

; serial_newline(): go to the start of the next line.
serial_newline:
    mov rdi, newline
    mov rsi, 2
    jmp serial_write

; platform_log(rdi = message, rsi = length): ArkPlatformApi.log.
; Prints one line, like the Linux platform does.
platform_log:
    call serial_write
    jmp serial_newline

section .rodata

newline: db 13, 10              ; Back to the start of the line, then down one.
hex_digits: db "0123456789ABCDEF"
