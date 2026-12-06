; Time, and the alarm that wakes the app.
;
; Two separate jobs:
;   - Telling the time (ArkInput.now_ms): from the CPU's cycle counter, the
;     TSC (time stamp counter). It goes up by itself inside the CPU, a few
;     billion times a second, and rdtsc reads it. timer_init measures how
;     many cycles make a millisecond; timer_now_ms divides by that.
;   - Waking the CPU: an alarm. Before the update loop sleeps (hlt), it
;     sets the timer to go off once, when the app next needs to run
;     (timer_arm). One interrupt then wakes it. An app with nothing to do
;     for a second sleeps for a second, instead of waking every millisecond.
; Counting the interrupts would tell the time too, but only if none is
; ever lost, and an emulator like QEMU can drop some when it can't keep up.
; Then the time falls behind. The TSC keeps counting whatever happens.
;
; Two old chips that every PC (and QEMU) has help:
;   PIT  The timer chip. It counts down on its own crystal, 1,193,182 times
;        a second, separately from the CPU. It has three counters
;        ("channels"):
;          0  Counts down once from what we set, then sends a signal
;             ("IRQ 0"): the alarm. 1193 counts are about a millisecond, and
;             the count is 16 bits, so one alarm is at most about 54 ms
;             away. A longer sleep is several alarms in a row.
;          2  Can count down once, and the program can read when it's done,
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
global timer_arm
global timer_tick_every_ms      ; For the hypervisor.
global timer_now_ms
global timer_ticks
global timer_tsc_per_ms         ; The hypervisor reads it too.

PIT_CHANNEL_0 equ 0x40          ; Write a starting count here, low byte first.
PIT_CHANNEL_2 equ 0x42
PIT_COMMAND   equ 0x43
; Channel 0, low byte then high byte, mode 2 ("rate generator": signal,
; reload, repeat), binary. Only the hypervisor uses it: it needs a steady
; tick to share the core out.
PIT_TICK_MODE equ 0x34

; Channel 0, low byte then high byte, mode 0 ("count down once, then
; set the output": the signal), counting in binary.
PIT_ALARM_MODE equ 0x30
PIT_FREQUENCY equ 1193182
PIT_COUNTS_PER_MS equ 1193      ; PIT_FREQUENCY / 1000, rounded.
; The longest alarm: 54 * 1193 = 64,422 still fits in 16 bits.
PIT_MAX_ALARM_MS equ 54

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
; is masked. With no IDT entry the CPU would fault and the program would
; halt, so it gets a handler that does nothing.
SPURIOUS_VECTOR equ IRQ_BASE + 7

; cpuid 0x80000007 sets edx bit 8 when the TSC is "invariant": it counts at
; the same speed whatever the CPU does (power saving, changing speed). Old
; CPUs without it slow the TSC down with the CPU, and the time drifts.
; A hypervisor may tell us the TSC's speed instead (VMware, KVM and Ark's
; own do): cpuid 1 sets ecx bit 31 under a hypervisor, leaf 0x40000000
; gives its highest leaf, and leaf 0x40000010 the speed in kHz (cycles per
; ms). Better than measuring there: a guest may be paused in the middle of
; the measurement, which would then count the pause too.
CPUID_FEATURES      equ 1
UNDER_HYPERVISOR    equ 1 << 31
CPUID_HYPERVISOR    equ 0x40000000
CPUID_HYPERVISOR_TSC equ 0x40000010
CPUID_MAX_EXTENDED equ 0x80000000
CPUID_POWER        equ 0x80000007
INVARIANT_TSC      equ 1 << 8

section .text

; timer_init(): measure the TSC, and set up the PIC, the PIT, and the IDT
; entry for the timer. Must run after exceptions_init and before
; paging_init, which makes the IDT read-only. Interrupts stay off (cli)
; until the program runs sti.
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

    ; --- The TSC's speed from the hypervisor, if there is one ---
.measure:
    mov eax, CPUID_FEATURES
    cpuid
    test ecx, UNDER_HYPERVISOR
    jz .measure_it
    mov eax, CPUID_HYPERVISOR
    cpuid
    cmp eax, CPUID_HYPERVISOR_TSC
    jb .measure_it
    cmp eax, CPUID_HYPERVISOR + 0xFF ; Above the hypervisor's range: no
    ja .measure_it                   ; hypervisor answered, it's garbage.
    mov eax, CPUID_HYPERVISOR_TSC
    cpuid
    test eax, eax
    jz .measure_it
    mov [tsc_per_ms], rax       ; kHz: cycles per millisecond.
    rdtsc
    shl rdx, 32
    or rax, rdx
    mov [tsc_start], rax        ; Time 0 is now.
    jmp .interrupts

    ; --- Measure the TSC against channel 2 ---
.measure_it:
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
.interrupts:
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

    ; PIT channel 0 stays quiet until the first timer_arm.

    pop rbx
    ret

; timer_tick_every_ms(): a timer interrupt every millisecond, for good,
; instead of alarms. The Ark hypervisor's scheduler runs on it.
timer_tick_every_ms:
    mov al, PIT_TICK_MODE
    out PIT_COMMAND, al
    mov al, PIT_COUNTS_PER_MS & 0xFF
    out PIT_CHANNEL_0, al
    mov al, PIT_COUNTS_PER_MS >> 8
    out PIT_CHANNEL_0, al
    ret

; timer_arm(rdi = ms): one timer interrupt in about rdi milliseconds, at
; least 1 and at most PIT_MAX_ALARM_MS: a longer wait has to arm again.
; Replaces an alarm that hasn't gone off yet. Only changes rax and rdi.
timer_arm:
    test rdi, rdi
    jnz .not_zero
    mov edi, 1
.not_zero:
    cmp rdi, PIT_MAX_ALARM_MS
    jbe .in_range
    mov edi, PIT_MAX_ALARM_MS
.in_range:
    imul edi, edi, PIT_COUNTS_PER_MS
    mov al, PIT_ALARM_MODE      ; Setting the mode stops the old count...
    out PIT_COMMAND, al
    mov eax, edi
    out PIT_CHANNEL_0, al
    mov al, ah
    out PIT_CHANNEL_0, al       ; ...and the high byte starts the new one.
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

not_invariant_message: db "arkos: the CPU's cycle counter may change speed, so the time may drift"
not_invariant_message_length equ $ - not_invariant_message

section .bss

alignb 8
; How many alarms have gone off. Not the time: some may be lost. The
; update loop only checks whether it changed. Only timer_interrupt
; writes it.
timer_ticks: resq 1
tsc_start:   resq 1             ; The TSC at time 0.
timer_tsc_per_ms:
tsc_per_ms:  resq 1             ; TSC cycles in one millisecond.
