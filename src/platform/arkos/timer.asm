; The millisecond timer: a counter that goes up by one every millisecond,
; so the kernel can tell the app the time (ArkInput.now_ms) and wake it up.
;
; Two old chips that every PC (and QEMU) has do the work:
;   PIT  The timer chip. It counts down on its own crystal, 1,193,182 times
;        a second, separately from the CPU. Each time it reaches 0 it sends
;        a signal ("IRQ 0") and starts again. We set it to start from 1193,
;        so it signals about 1000 times a second.
;   PIC  The interrupt controller. It passes the PIT's signal on to the CPU
;        as an interrupt with a number (a "vector"), which the CPU looks up
;        in the IDT to find our handler.
;
; On each interrupt the CPU stops whatever it is doing between two
; instructions (or wakes from hlt), saves where it was, and runs
; timer_interrupt, which adds one to ticks_ms. iretq then goes back to
; exactly where the CPU was.
;
; The PIT's real rate is 1,193,182 / 1193 = 1000.15 a second, so ticks_ms
; runs about 0.015% fast (13 seconds a day). Fine for timeouts; not a clock
; to set the date by.

[bits 64]

extern idt_set_gate             ; In idt.asm.

global timer_init
global ticks_ms

PIT_CHANNEL_0 equ 0x40          ; Write the starting count here, low byte first.
PIT_COMMAND   equ 0x43
; Channel 0, low byte then high byte, mode 2 ("rate generator": signal,
; reload, repeat), counting in binary.
PIT_MODE      equ 0x34
PIT_FREQUENCY equ 1193182
PIT_COUNT     equ 1193          ; PIT_FREQUENCY / 1000, rounded.

; The PIC is two chips: the first handles IRQs 0-7, the second 8-15.
PIC1_COMMAND equ 0x20
PIC1_DATA    equ 0x21
PIC2_COMMAND equ 0xA0
PIC2_DATA    equ 0xA1
PIC_END_OF_INTERRUPT equ 0x20

; By default the first PIC sends IRQs 0-7 as vectors 8-15, which the CPU
; already uses for its own exceptions: the timer would look like a double
; fault (8). So move them to 32 and up, right after the exceptions.
IRQ_BASE     equ 32
TIMER_VECTOR equ IRQ_BASE + 0

section .text

; timer_init(): set up the PIC and the PIT, and the IDT entry for the timer.
; Must run after exceptions_init and before paging_init, which makes the IDT
; read-only. Interrupts stay off (cli) until the kernel runs sti.
timer_init:
    ; --- IDT entry ---
    mov rdi, TIMER_VECTOR
    mov rsi, timer_interrupt
    xor edx, edx                ; IST 0: run on the current stack, not the
                                ; emergency one, so an exception inside the
                                ; handler can't overwrite it.
    call idt_set_gate

    ; --- PIC ---
    ; Starting the chips over is a fixed sequence of four "initialization
    ; command words" (ICW1-4). The boot sector masked every line already.
    mov al, 0x11                ; ICW1: start over, and ICW4 will follow.
    out PIC1_COMMAND, al
    out PIC2_COMMAND, al
    mov al, IRQ_BASE            ; ICW2: the first chip's IRQs start at vector 32...
    out PIC1_DATA, al
    mov al, IRQ_BASE + 8        ; ...and the second chip's at 40.
    out PIC2_DATA, al
    mov al, 4                   ; ICW3: the second chip is wired to line 2 (bit 2)...
    out PIC1_DATA, al
    mov al, 2                   ; ...and is told so (its number, 2).
    out PIC2_DATA, al
    mov al, 1                   ; ICW4: 8086 mode, the only one x86 uses.
    out PIC1_DATA, al
    out PIC2_DATA, al

    ; Mask every line except the timer (bit 0 = IRQ 0).
    mov al, 0xFE
    out PIC1_DATA, al
    mov al, 0xFF
    out PIC2_DATA, al

    ; --- PIT ---
    mov al, PIT_MODE
    out PIT_COMMAND, al
    mov al, PIT_COUNT & 0xFF
    out PIT_CHANNEL_0, al
    mov al, PIT_COUNT >> 8
    out PIT_CHANNEL_0, al
    ret

; The timer's interrupt handler. It runs in the middle of anything, the app
; included, so it must leave every register as it found it: it only uses
; rax, and saves it. It calls nothing, so the stack's alignment doesn't
; matter.
timer_interrupt:
    push rax
    inc qword [ticks_ms]
    ; Tell the PIC we're done, or it won't send the next one.
    mov al, PIC_END_OF_INTERRUPT
    out PIC1_COMMAND, al
    pop rax
    iretq

section .bss

; Milliseconds since timer_init. Only timer_interrupt writes it. 64 bits
; won't run out for about 584 million years.
alignb 8
ticks_ms: resq 1
