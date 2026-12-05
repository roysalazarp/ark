; Which guest runs next, and how much CPU each one has used.
;
; All guests share one CPU core, in turns. The timer (timer.asm, 1000 times
; a second) ends every guest's turn the same way: its interrupt makes the
; running guest exit. A guest keeps the core for SLICE_MS milliseconds, then
; the next one gets it, round and round. A guest that runs hlt gives the
; core up early, and waits for its next tick. With nobody to run, the core
; sleeps (hlt) too.
;
; Each guest asked for a share of the core (its app's ARK_APP_RESOURCES):
; N percent means it may run N ms in every PERIOD_MS = 100 ms. We measure
; each turn with the CPU's cycle counter (TSC), from entry to exit. Once a
; guest has used its share, it sits out until the next period. So a guest
; that never stops (test/spinner.asm) still gets only what it asked for.
;
; The same measurements are kept in all, for billing: every REPORT_MS we
; print how much CPU time and how many exits each guest has used so far.
;
; Each guest also gets its own timer interrupts, as its kernel asked its
; (acted out) PIC and PIT for: an Ark kernel sets one alarm before it
; sleeps, for when its app next needs to run. We "inject" the interrupt on
; the next entry, once the guest has interrupts on. Until then a sleeping
; guest isn't entered at all, so it costs nothing.
;
; Switching guests means loading the other one's VMCS, and swapping the FPU
; and SSE registers, which VT-x doesn't do for us.

[bits 64]

%include "hypervisor.inc"

extern enter_guest              ; In vmx.asm.
extern vmwrite_failed
extern proc_controls
extern current_guest
extern timer_ticks              ; In timer.asm.
extern timer_tsc_per_ms
extern host_stack_top           ; In hypervisor.asm.
extern guests
extern guest_count
extern write_decimal
extern platform_log             ; In serial.asm.
extern serial_write
extern serial_newline

global schedule
global current_index
global entry_tsc

SLICE_MS  equ 10
REPORT_MS equ 10000

section .text

; Picks a guest and enters it. Jumped to, never called: it starts the stack
; over, since nothing below it is needed any more.
schedule:
    mov rsp, host_stack_top
    call next_period
    call deliver_ticks

    ; The current guest keeps the core until its turn is over.
    mov rbx, [current_guest]
    test rbx, rbx
    jz .pick
    call can_run
    jz .pick
    mov rax, [timer_ticks]
    sub rax, [turn_start]
    cmp rax, SLICE_MS
    jb .run

    ; The next guest that can run, after the current one, the current one last.
.pick:
    mov rcx, [guest_count]
    mov rdx, [current_index]
.next_candidate:
    inc rdx
    cmp rdx, [guest_count]
    jb .in_range
    xor edx, edx
.in_range:
    mov rbx, [guests + rdx * 8]
    call can_run
    jnz .found
    dec rcx
    jnz .next_candidate

    ; Nobody can run now. If any guest hasn't stopped, it's waiting for a
    ; tick or for its next period: sleep until the next tick and look again.
    xor ecx, ecx
.next_alive:
    cmp rcx, [guest_count]
    jae .all_stopped
    mov rbx, [guests + rcx * 8]
    cmp byte [rbx + G_STATE], STATE_STOPPED
    jne .sleep
    inc rcx
    jmp .next_alive
.all_stopped:
    mov rdi, all_stopped_message
    mov rsi, all_stopped_message_length
    call platform_log
.halt:
    cli
    hlt
    jmp .halt
.sleep:
    sti                         ; "sti; hlt" can't miss the tick: sti takes
    hlt                         ; effect after hlt has started.
    cli
    jmp schedule

.found:
    mov [current_index], rdx
    mov rax, [timer_ticks]
    mov [turn_start], rax
.run:
    call switch_to
    call prepare_entry
    rdtsc                       ; The turn starts: exits.asm counts from here.
    shl rdx, 32
    or rax, rdx
    mov [entry_tsc], rax
    mov rdi, rbx
    jmp enter_guest

; can_run(rbx = guest) -> ZF clear if it may run now: it's ready, and it
; hasn't used up its share of this period.
can_run:
    cmp byte [rbx + G_STATE], STATE_RUNNING
    jne .no
    mov rax, [rbx + G_USED]
    cmp rax, [rbx + G_BUDGET]
    jae .no
    or eax, 1                   ; Clears ZF.
    ret
.no:
    xor eax, eax                ; Sets ZF.
    ret

; next_period(): every PERIOD_MS, each guest's share starts over. What it
; ran past its share last time (up to a tick, since only the timer can stop
; it) counts against this one. Every REPORT_MS, print what each has used.
next_period:
    mov rax, [timer_ticks]
    sub rax, [period_start]
    cmp rax, PERIOD_MS
    jb .report
    mov rax, [timer_ticks]
    mov [period_start], rax
    xor ecx, ecx
.next_guest:
    cmp rcx, [guest_count]
    jae .report
    mov rdx, [guests + rcx * 8]
    mov rax, [rdx + G_USED]
    sub rax, [rdx + G_BUDGET]   ; used = max(used - budget, 0)
    jae .store
    xor eax, eax
.store:
    mov [rdx + G_USED], rax
    inc rcx
    jmp .next_guest
.report:
    mov rax, [timer_ticks]
    sub rax, [report_start]
    cmp rax, REPORT_MS
    jb .done
    mov rax, [timer_ticks]
    mov [report_start], rax
    call usage_report
.done:
    ret

; usage_report(): for each guest, "hypervisor: guest N used X ms of CPU and
; Y exits so far". What a cloud would bill.
usage_report:
    push rbx
    push r12
    sub rsp, 8
    xor r12d, r12d
.next_guest:
    cmp r12, [guest_count]
    jae .done
    mov rbx, [guests + r12 * 8]
    mov rdi, guest_message
    mov rsi, guest_message_length
    call serial_write
    mov rdi, [rbx + G_NUMBER]
    call write_decimal
    mov rdi, used_message
    mov rsi, used_message_length
    call serial_write
    mov rax, [rbx + G_TOTAL]    ; Cycles -> ms.
    xor edx, edx
    mov rcx, [timer_tsc_per_ms]
    test rcx, rcx
    jz .no_clock
    div rcx
.no_clock:
    mov rdi, rax
    call write_decimal
    mov rdi, cpu_message
    mov rsi, cpu_message_length
    call serial_write
    mov rdi, [rbx + G_EXITS]
    call write_decimal
    mov rdi, exits_message
    mov rsi, exits_message_length
    call serial_write
    cmp byte [rbx + G_STATE], STATE_STOPPED
    jne .end_line
    mov rdi, stopped_message
    mov rsi, stopped_message_length
    call serial_write
.end_line:
    call serial_newline
    inc r12
    jmp .next_guest
.done:
    add rsp, 8
    pop r12
    pop rbx
    ret

; deliver_ticks(): once per new tick of ours, give every guest whose timer
; is due a tick of its own, and wake those waiting for one. A guest's timer
; is due when its one alarm (PIT mode 0) has gone off, or, in the old
; every-count mode, on every tick.
deliver_ticks:
    mov rax, [timer_ticks]
    cmp rax, [delivered_ticks]
    je .done
    mov [delivered_ticks], rax
    xor ecx, ecx
.next_guest:
    cmp rcx, [guest_count]
    jae .done
    mov rdx, [guests + rcx * 8]
    inc rcx
    cmp byte [rdx + G_STATE], STATE_STOPPED
    je .next_guest
    ; Its timer is on once its PIT channel 0 has a count, its PIC's setup
    ; is done, and the PIC lets IRQ 0 through.
    cmp byte [rdx + G_PIT0_BYTES], 2
    jne .next_guest
    cmp byte [rdx + G_PIC_STEP], 0
    jne .next_guest
    test byte [rdx + G_PIC_MASK], 1
    jnz .next_guest
    cmp byte [rdx + G_PIT0_MODE], 0
    jne .tick
    rdtsc                       ; One alarm: has it gone off yet?
    shl rdx, 32                 ; (rdtsc writes rdx: load the guest again.)
    or rax, rdx
    mov rdx, [guests + rcx * 8 - 8]
    cmp rax, [rdx + G_PIT0_DONE]
    jb .next_guest
    mov qword [rdx + G_PIT0_DONE], -1 ; It goes off once.
.tick:
    mov byte [rdx + G_TICK], 1
    mov byte [rdx + G_STATE], STATE_RUNNING
    jmp .next_guest
.done:
    ret

; switch_to(rbx = guest): make its VMCS the current one, and give it its
; FPU and SSE registers, if it isn't the one loaded already.
switch_to:
    cmp rbx, [loaded_guest]
    je .done
    mov rax, [loaded_guest]
    test rax, rax
    jz .load
    fxsave64 [rax + G_FX]
.load:
    fxrstor64 [rbx + G_FX]
    mov rax, [rbx + G_VMCS]
    push rax
    vmptrld [rsp]
    pop rax
    jbe .failed
    mov [loaded_guest], rbx
.done:
    ret
.failed:
    mov rdi, vmptrld_failed_message
    mov rsi, vmptrld_failed_message_length
    call platform_log
    jmp schedule.halt

; prepare_entry(rbx = guest): if a tick waits for it, deliver it on entry,
; or, if it has interrupts off right now, exit as soon as it turns them on
; ("interrupt window"), and deliver it then.
prepare_entry:
    mov r12, [proc_controls]
    cmp byte [rbx + G_TICK], 0
    je .write_controls
    VMREAD rax, GUEST_RFLAGS
    test eax, 1 << 9            ; IF: interrupts on?
    jz .wait_for_window
    VMREAD rax, GUEST_INTERRUPTIBILITY
    test eax, 3                 ; Blocked for one instruction (sti, mov ss)?
    jnz .wait_for_window
    movzx eax, byte [rbx + G_PIC_BASE] ; The timer's vector: IRQ 0.
    or eax, INTERRUPTION_VALID
    VMWRITE ENTRY_INTERRUPTION, rax
    mov byte [rbx + G_TICK], 0
    jmp .write_controls
.wait_for_window:
    or r12, PROC_INTERRUPT_WINDOW_EXITING
.write_controls:
    VMWRITE PROC_CONTROLS, r12
    ret

section .rodata

all_stopped_message: db "hypervisor: every guest has stopped"
all_stopped_message_length equ $ - all_stopped_message
vmptrld_failed_message: db "hypervisor: vmptrld failed"
vmptrld_failed_message_length equ $ - vmptrld_failed_message
guest_message: db "hypervisor: guest "
guest_message_length equ $ - guest_message
used_message: db " used "
used_message_length equ $ - used_message
cpu_message: db " ms of CPU and "
cpu_message_length equ $ - cpu_message
exits_message: db " exits so far"
exits_message_length equ $ - exits_message
stopped_message: db " (stopped)"
stopped_message_length equ $ - stopped_message

section .bss

alignb 8
current_index:   resq 1         ; Index in guests[] of the guest whose turn it is.
turn_start:      resq 1         ; timer_ticks when its turn began.
entry_tsc:       resq 1         ; The TSC when it was last entered.
period_start:    resq 1         ; timer_ticks when this period began.
report_start:    resq 1         ; timer_ticks at the last usage report.
delivered_ticks: resq 1         ; timer_ticks when guests last got a tick.
loaded_guest:    resq 1         ; Whose VMCS and FPU registers are loaded.
