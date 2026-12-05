; Time, and the millisecond tick that wakes the app.
;
; Two separate jobs:
;   - Telling the time (ArkInput.now_ms): from the CPU's cycle counter, the
;     TSC (time stamp counter). It goes up by itself inside the CPU, a few
;     billion times a second, and rdtsc reads it. timer_init measures how
;     many cycles make a millisecond; timer_now_ms divides by that.
;   - Waking the CPU: a timer interrupt about every millisecond, so the
;     kernel's update loop runs again after hlt.
; Counting the interrupts would tell the time too, but only if none is
; ever lost, and an emulator like QEMU can drop some when it can't keep up.
; Then the time falls behind. The TSC keeps counting whatever happens.
;
; Two old chips that every PC (and QEMU) has help:
;   PIT  The timer chip. It counts down on its own crystal, 1,193,182 times
;        a second, separately from the CPU. It has three counters
;        ("channels"):
;          0  Sends a signal ("IRQ 0") each time it reaches 0, and starts
;             again. We set it to start from 1193: about 1000 times a second.
;          2  Can count down once, and the kernel can read when it's done,
;             without interrupts. timer_init uses it to measure the TSC.
;   PIC  The interrupt controller. It passes channel 0's signal on to the
;        CPU as an interrupt with a number (a "vector"), which the CPU looks
;        up in the IDT to find our handler.
;
; On each interrupt the CPU stops whatever it is doing between two
; instructions (or wakes from hlt), saves where it was, and runs
; timer_interrupt, which adds one to timer_ticks. iretq then goes back to
; exactly where the CPU was.

[bits 64]

extern idt_set_gate             ; In idt.asm.
extern platform_log             ; In serial.asm.

global timer_init
global timer_now_ms
global timer_ticks

PIT_CHANNEL_0 equ 0x40          ; Write a starting count here, low byte first.
PIT_CHANNEL_2 equ 0x42
PIT_COMMAND   equ 0x43
; Channel 0, low byte then high byte, mode 2 ("rate generator": signal,
; reload, repeat), counting in binary.
PIT_TICK_MODE equ 0x34
PIT_FREQUENCY equ 1193182
PIT_TICK_COUNT equ 1193         ; PIT_FREQUENCY / 1000, rounded.

; Channel 2, low byte then high byte, mode 0 ("count down once, then set
; the output"), binary.
PIT_ONCE_MODE equ 0xB0
; Measure for 50 ms: the longer, the more exact, and a 16-bit count can't
; go past about 55 ms. 1,193,182 * 0.05 = 59,659.
MEASURE_MS    equ 50
MEASURE_COUNT equ 59659

; Port 0x61, an old "system control" port, wires channel 2 up:
SYSTEM_CONTROL       equ 0x61
CHANNEL_2_GATE       equ 1 << 0 ; Write: 1 lets channel 2 count.
SPEAKER              equ 1 << 1 ; Write: 1 sends channel 2 to the PC speaker. Keep off.
CHANNEL_2_OUTPUT     equ 1 << 5 ; Read: 1 once channel 2 has counted down.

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

; When a line's signal goes away before the CPU asks the first PIC which
; line it was, the PIC still has to answer, and it answers IRQ 7: a
; "spurious" interrupt that no device sent. It can come even though IRQ 7
; is masked. With no IDT entry the CPU would fault and the kernel would
; halt, so it gets a handler that does nothing.
SPURIOUS_VECTOR equ IRQ_BASE + 7

; cpuid 0x80000007 sets edx bit 8 when the TSC is "invariant": it counts at
; the same speed whatever the CPU does (power saving, changing speed). Old
; CPUs without it slow the TSC down with the CPU, and the time drifts.
CPUID_MAX_EXTENDED equ 0x80000000
CPUID_POWER        equ 0x80000007
INVARIANT_TSC      equ 1 << 8

section .text

; timer_init(): measure the TSC, and set up the PIC, the PIT, and the IDT
; entry for the timer. Must run after exceptions_init and before
; paging_init, which makes the IDT read-only. Interrupts stay off (cli)
; until the kernel runs sti.
timer_init:
    push rbx                    ; Callers expect rbx kept; cpuid and we use it.

    ; --- Invariant TSC? ---
    ; Ask for the highest extended cpuid leaf first: asking for one that
    ; isn't there gives back garbage.
    mov eax, CPUID_MAX_EXTENDED
    cpuid
    cmp eax, CPUID_POWER
    jb .not_invariant
    mov eax, CPUID_POWER
    cpuid
    test edx, INVARIANT_TSC
    jnz .measure
.not_invariant:
    ; Use it anyway: nothing better yet. But say so, like the canary does.
    mov rdi, not_invariant_message
    mov rsi, not_invariant_message_length
    call platform_log

    ; --- Measure the TSC against channel 2 ---
.measure:
    in al, SYSTEM_CONTROL
    and al, ~SPEAKER
    or al, CHANNEL_2_GATE
    out SYSTEM_CONTROL, al
    mov al, PIT_ONCE_MODE       ; Setting the mode turns the output off...
    out PIT_COMMAND, al
    mov al, MEASURE_COUNT & 0xFF
    out PIT_CHANNEL_2, al
    mov al, MEASURE_COUNT >> 8
    out PIT_CHANNEL_2, al       ; ...and this starts the count down.

    rdtsc                       ; The TSC, split: high half in edx, low in eax.
    shl rdx, 32
    or rax, rdx
    mov rbx, rax                ; rbx = the TSC at the start.
.wait:
    in al, SYSTEM_CONTROL
    test al, CHANNEL_2_OUTPUT
    jz .wait                    ; Not counted down yet.
    rdtsc
    shl rdx, 32
    or rax, rdx                 ; rax = the TSC 50 ms later.

    mov [tsc_start], rax        ; Time 0 is here, the end of the measuring.
    sub rax, rbx                ; Cycles in 50 ms...
    xor edx, edx
    mov ecx, MEASURE_MS
    div rcx                     ; ...divided by 50: cycles per millisecond.
    mov [tsc_per_ms], rax

    ; Channel 2 done: stop it.
    in al, SYSTEM_CONTROL
    and al, ~(CHANNEL_2_GATE | SPEAKER)
    out SYSTEM_CONTROL, al

    ; --- IDT entry ---
    mov rdi, TIMER_VECTOR
    mov rsi, timer_interrupt
    xor edx, edx                ; IST 0: run on the current stack, not the
                                ; emergency one, so an exception inside the
                                ; handler can't overwrite it.
    call idt_set_gate
    mov rdi, SPURIOUS_VECTOR
    mov rsi, spurious_interrupt
    xor edx, edx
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

    ; --- PIT channel 0: the wake-up tick ---
    mov al, PIT_TICK_MODE
    out PIT_COMMAND, al
    mov al, PIT_TICK_COUNT & 0xFF
    out PIT_CHANNEL_0, al
    mov al, PIT_TICK_COUNT >> 8
    out PIT_CHANNEL_0, al

    pop rbx
    ret

; timer_now_ms() -> rax: milliseconds since timer_init, from the TSC.
; Only changes rax and rdx.
timer_now_ms:
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, [tsc_start]
    xor edx, edx
    div qword [tsc_per_ms]
    ret

; The timer's interrupt handler. It runs in the middle of anything, the app
; included, so it must leave every register as it found it: it only uses
; rax, and saves it. It calls nothing, so the stack's alignment doesn't
; matter.
timer_interrupt:
    push rax
    inc qword [timer_ticks]
    ; Tell the PIC we're done, or it won't send the next one.
    mov al, PIC_END_OF_INTERRUPT
    out PIC1_COMMAND, al
    pop rax
    iretq

; The spurious IRQ 7 handler. No device asked for anything, so there is
; nothing to do. No end of interrupt either: the PIC didn't count this one
; as started, so telling it one ended could end a real one instead.
spurious_interrupt:
    iretq

section .rodata

not_invariant_message: db "ark os: the CPU's cycle counter may change speed, so the time may drift"
not_invariant_message_length equ $ - not_invariant_message

section .bss

alignb 8
; How many timer interrupts have come. Not the time: some may be lost.
; The update loop only checks whether it changed. Only timer_interrupt
; writes it.
timer_ticks: resq 1
tsc_start:   resq 1             ; The TSC at time 0.
tsc_per_ms:  resq 1             ; TSC cycles in one millisecond.
