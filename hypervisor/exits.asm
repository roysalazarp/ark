; What to do on each VM exit, and the devices we act out for guests.
;
; A guest can run any code, but every in and out instruction exits (the
; guest never touches a real device), and so do hlt, cpuid, rdmsr and wrmsr.
; We act out just the devices an Ark kernel uses:
;   serial port (COM1)  each guest's lines come out on ours, with
;                       "[guest N] " in front
;   PIC and PIT         its timer, once it has set them up as Ark's
;                       timer.asm does: in mode 0 one alarm, when its
;                       count runs out (to the next millisecond); in
;                       mode 2 a tick every millisecond
;   PIT channel 2       counts down in real time, for a kernel that
;                       measures the CPU's cycle counter itself (Ark's
;                       asks cpuid instead, see .cpuid)
;   PCI                 an empty bus: no devices
; Any other port reads as all ones and ignores writes, like an empty one.
;
; A guest that crashes (a triple fault), reaches for memory it doesn't
; have, or does something we don't support is stopped. The others carry on.

[bits 64]

%include "hypervisor.inc"

extern current_guest            ; In vmx.asm.
extern vmwrite_failed
extern schedule                 ; In scheduler.asm.
extern entry_tsc
extern write_decimal            ; In hypervisor.asm.
extern serial_write             ; In serial.asm.
extern serial_write_hex
extern serial_newline
extern timer_tsc_per_ms         ; In timer.asm.

global handle_exit

; The ports we act out.
COM1_DATA          equ 0x3F8
COM1_LINE_CONTROL  equ 0x3FB
COM1_LINE_STATUS   equ 0x3FD
COM1_DIVISOR_LATCH equ 0x80     ; Line control bit: data port writes set the speed.
COM1_READY         equ 0x60     ; Line status: ready to send, all sent.
PIC1_COMMAND       equ 0x20
PIC1_DATA          equ 0x21
PIC2_DATA          equ 0xA1
PIC_ICW1           equ 0x10     ; Command bit: start the setup sequence.
PIT_CHANNEL_0      equ 0x40
PIT_CHANNEL_2      equ 0x42
PIT_COMMAND        equ 0x43
SYSTEM_CONTROL     equ 0x61
CHANNEL_2_OUTPUT   equ 1 << 5
PIT_FREQUENCY      equ 1193182
HYPERVISOR_LEAVES   equ 0x40000000
HYPERVISOR_TSC_LEAF equ 0x40000010
PCI_DATA           equ 0xCFC

; I/O exit qualification.
IO_SIZE   equ 7                 ; Bits 0-2: bytes - 1.
IO_IN     equ 1 << 3
IO_STRING equ 1 << 4            ; ins/outs: not supported.

RFLAGS_IF equ 1 << 9
EFER_LONG_MODE equ (1 << 10) | (1 << 8) ; LMA and LME: must stay on.

section .text

; Jumped to from vm_exit, on host_stack_top, with the guest's registers in
; its struct. Everything here ends by jumping to schedule.
handle_exit:
    mov r15, [current_guest]    ; r15 = the guest, everywhere below.
    ; Count the turn that just ended: the cycles since entry (scheduler.asm),
    ; against its share and its bill, and one more exit.
    rdtsc
    shl rdx, 32
    or rax, rdx
    sub rax, [entry_tsc]
    add [r15 + G_USED], rax
    add [r15 + G_TOTAL], rax
    inc qword [r15 + G_EXITS]
    VMREAD rax, EXIT_REASON
    test eax, EXIT_ENTRY_FAILED
    jnz .entry_failed
    movzx eax, ax               ; The basic reason: the low 16 bits.
    cmp eax, EXIT_EXTERNAL_INTERRUPT
    je .external_interrupt
    cmp eax, EXIT_IO
    je .io
    cmp eax, EXIT_HLT
    je .hlt
    cmp eax, EXIT_INTERRUPT_WINDOW
    je schedule                 ; scheduler.asm delivers the waiting tick.
    cmp eax, EXIT_CPUID
    je .cpuid
    cmp eax, EXIT_RDMSR
    je .rdmsr
    cmp eax, EXIT_WRMSR
    je .wrmsr
    cmp eax, EXIT_CR_ACCESS
    je .cr_access
    cmp eax, EXIT_TRIPLE_FAULT
    je .triple_fault
    cmp eax, EXIT_EPT_VIOLATION
    je .ept_violation
    mov rdi, unexpected_message
    mov rsi, unexpected_message_length
    mov rdx, rax
    jmp stop_guest

; --- Our timer ---------------------------------------------------------------
; The interrupt is still waiting at the PIC. Let it in for one instruction:
; timer.asm's handler counts the tick. scheduler.asm then decides whether
; this guest's turn is over.
.external_interrupt:
    sti
    nop                         ; sti takes effect after the next instruction.
    cli
    jmp schedule

; --- hlt: the guest waits for its next tick ------------------------------------
.hlt:
    call skip_instruction
    VMREAD rax, GUEST_RFLAGS
    test eax, RFLAGS_IF
    jz .halted_for_good
    cmp byte [r15 + G_TICK], 0  ; A tick is already waiting: no need to wait.
    jne schedule
    mov byte [r15 + G_STATE], STATE_WAITING
    jmp schedule
.halted_for_good:
    ; Interrupts off: nothing can wake it, as on a real machine.
    mov rdi, halted_message
    mov rsi, halted_message_length
    xor edx, edx
    jmp stop_guest

; --- cpuid: the real answer, but without VT-x, and "a hypervisor is here" ---
; Leaves 0x40000000 and up are kept for hypervisors to describe themselves.
; Ours answers two, as VMware and KVM do:
;   0x40000000  the highest such leaf, and our name, "ArkArkArkArk"
;   0x40000010  the CPU's cycle counter (TSC) speed in kHz: cycles per ms
; With it, a guest's kernel needn't measure the cycle counter itself. It
; can't measure it well here anyway: it times the PIT's countdown, and if
; its turn ends before the countdown does, it only notices on its next
; turn, so the count looks longer than it was.
.cpuid:
    call skip_instruction
    mov eax, [r15 + G_REGISTERS + REG_RAX * 8]
    mov ecx, [r15 + G_REGISTERS + REG_RCX * 8]
    mov r12d, eax
    and eax, 0xFFFFFF00
    cmp eax, HYPERVISOR_LEAVES
    je .cpuid_ours
    mov eax, r12d
    cpuid
    cmp r12d, 1
    jne .cpuid_store
    and ecx, ~(1 << 5)          ; No VT-x for guests.
    or ecx, 1 << 31             ; The "running under a hypervisor" bit.
.cpuid_store:
    mov [r15 + G_REGISTERS + REG_RAX * 8], rax
    mov [r15 + G_REGISTERS + REG_RBX * 8], rbx
    mov [r15 + G_REGISTERS + REG_RCX * 8], rcx
    mov [r15 + G_REGISTERS + REG_RDX * 8], rdx
    jmp schedule
.cpuid_ours:
    xor eax, eax                ; Leaves we don't have: all zeros.
    xor ebx, ebx
    xor ecx, ecx
    xor edx, edx
    cmp r12d, HYPERVISOR_LEAVES
    jne .not_name
    mov eax, HYPERVISOR_TSC_LEAF
    mov ebx, "ArkA"
    mov ecx, "rkAr"
    mov edx, "kArk"
.not_name:
    cmp r12d, HYPERVISOR_TSC_LEAF
    jne .cpuid_store
    mov eax, [timer_tsc_per_ms]
    jmp .cpuid_store

; --- MSRs: only EFER, kept in the VMCS. Others read 0, writes are ignored. ---
.rdmsr:
    call skip_instruction
    xor eax, eax
    cmp dword [r15 + G_REGISTERS + REG_RCX * 8], MSR_EFER
    jne .rdmsr_store
    VMREAD rax, GUEST_EFER
.rdmsr_store:
    mov rdx, rax
    shr rdx, 32
    mov eax, eax                ; Clears the top half.
    mov [r15 + G_REGISTERS + REG_RAX * 8], rax
    mov [r15 + G_REGISTERS + REG_RDX * 8], rdx
    jmp schedule
.wrmsr:
    call skip_instruction
    cmp dword [r15 + G_REGISTERS + REG_RCX * 8], MSR_EFER
    jne schedule
    mov eax, [r15 + G_REGISTERS + REG_RAX * 8]
    mov edx, [r15 + G_REGISTERS + REG_RDX * 8]
    shl rdx, 32
    or rax, rdx
    or rax, EFER_LONG_MODE      ; It may turn on NX, not leave 64-bit mode.
    VMWRITE GUEST_EFER, rax
    jmp schedule

; --- Control registers ---
; Only mov to and from cr3 can exit, and only on CPUs whose VT-x insists.
; The other exits here mean it tried to change a CR0 or CR4 bit VT-x needs.
.cr_access:
    VMREAD r12, EXIT_QUALIFICATION
    mov eax, r12d
    and eax, 0xF                ; Bits 0-3: which control register.
    cmp eax, 3
    jne .cr_refused
    mov r13d, r12d
    shr r13d, 8
    and r13d, 0xF               ; Bits 8-11: which general register.
    cmp r13d, REG_RSP
    je .cr_refused
    call skip_instruction
    test r12d, 3 << 4           ; Bits 4-5: 0 = mov to cr3, 1 = from.
    jnz .from_cr3
    VMWRITE GUEST_CR3, [r15 + G_REGISTERS + r13 * 8]
    jmp schedule
.from_cr3:
    VMREAD rax, GUEST_CR3
    mov [r15 + G_REGISTERS + r13 * 8], rax
    jmp schedule
.cr_refused:
    mov rdi, cr_refused_message
    mov rsi, cr_refused_message_length
    mov rdx, r12
    jmp stop_guest

; --- Crashes ---
.triple_fault:
    ; An exception while handling an exception while handling one: a real
    ; machine resets. We stop the guest.
    mov rdi, triple_fault_message
    mov rsi, triple_fault_message_length
    xor edx, edx
    jmp stop_guest
.ept_violation:
    ; It reached for an address outside its memory: another guest's, ours,
    ; or a device's. EPT has no entry for it.
    mov rdi, ept_violation_message
    mov rsi, ept_violation_message_length
    VMREAD rdx, GUEST_PHYSICAL_ADDRESS
    jmp stop_guest
.entry_failed:
    ; The CPU checked the guest's state on entry and refused it.
    mov rdi, entry_failed_message
    mov rsi, entry_failed_message_length
    movzx edx, ax
    jmp stop_guest

; --- I/O ports ---
.io:
    VMREAD r12, EXIT_QUALIFICATION
    test r12d, IO_STRING
    jnz .string_io
    mov r13d, r12d
    and r13d, IO_SIZE
    inc r13d                    ; r13 = bytes: 1, 2 or 4.
    mov r14, r12
    shr r14, 16
    and r14d, 0xFFFF            ; r14 = the port.
    call skip_instruction
    test r12d, IO_IN
    jnz .in
    mov edi, r14d
    mov rsi, [r15 + G_REGISTERS + REG_RAX * 8]
    call port_write
    jmp schedule
.in:
    mov edi, r14d
    call port_read              ; eax = the value.
    ; Into al, ax or eax, like the real instruction.
    mov rcx, [r15 + G_REGISTERS + REG_RAX * 8]
    cmp r13d, 1
    jne .in_not_byte
    mov cl, al
    jmp .in_store
.in_not_byte:
    cmp r13d, 2
    jne .in_dword
    mov cx, ax
    jmp .in_store
.in_dword:
    mov ecx, eax                ; Clears the top half, as in eax, dx does.
.in_store:
    mov [r15 + G_REGISTERS + REG_RAX * 8], rcx
    jmp schedule
.string_io:
    mov rdi, string_io_message
    mov rsi, string_io_message_length
    mov rdx, r12
    jmp stop_guest

; skip_instruction(): move the guest past the instruction that exited,
; since we did its work. Also clears "blocked by sti": that only lasts one
; instruction, the one we skipped.
skip_instruction:
    VMREAD rax, GUEST_RIP
    VMREAD rcx, EXIT_INSTRUCTION_LENGTH
    add rax, rcx
    VMWRITE GUEST_RIP, rax
    VMREAD rax, GUEST_INTERRUPTIBILITY
    and eax, ~3
    VMWRITE GUEST_INTERRUPTIBILITY, rax
    ret

; stop_guest(r15 = guest, rdi = why, rsi = its length, rdx = a number to
; show, or 0): prints "hypervisor: guest N stopped: why [number]", stops it,
; and schedules another.
stop_guest:
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    call flush_line             ; Whatever it printed last, first.
    mov rdi, hypervisor_guest
    mov rsi, hypervisor_guest_length
    call serial_write
    call write_guest_number
    mov rdi, stopped_message
    mov rsi, stopped_message_length
    call serial_write
    mov rdi, r12
    mov rsi, r13
    call serial_write
    test r14, r14
    jz .end_line
    mov rdi, space
    mov rsi, 1
    call serial_write
    mov rdi, r14
    call serial_write_hex
.end_line:
    call serial_newline
    mov byte [r15 + G_STATE], STATE_STOPPED
    jmp schedule

; Prints the guest's number.
write_guest_number:
    mov rdi, [r15 + G_NUMBER]
    jmp write_decimal

; flush_line(): prints the guest's unfinished line, as "[guest N] text".
flush_line:
    cmp word [r15 + G_LINE_LENGTH], 0
    je .done
    mov rdi, line_start
    mov rsi, line_start_length
    call serial_write
    call write_guest_number
    mov rdi, line_middle
    mov rsi, line_middle_length
    call serial_write
    lea rdi, [r15 + G_LINE]
    movzx esi, word [r15 + G_LINE_LENGTH]
    call serial_write
    call serial_newline
    mov word [r15 + G_LINE_LENGTH], 0
.done:
    ret

; port_write(edi = port, rsi = value; r15 = guest): out, acted out.
port_write:
    cmp edi, COM1_DATA
    je .serial_data
    cmp edi, COM1_LINE_CONTROL
    je .serial_line_control
    cmp edi, PIC1_COMMAND
    je .pic_command
    cmp edi, PIC1_DATA
    je .pic_data
    cmp edi, PIT_COMMAND
    je .pit_command
    cmp edi, PIT_CHANNEL_0
    je .pit_channel_0
    cmp edi, PIT_CHANNEL_2
    je .pit_channel_2
    cmp edi, SYSTEM_CONTROL
    je .system_control
    ret                         ; Any other port: ignored.

.serial_data:
    test byte [r15 + G_SERIAL_LCR], COM1_DIVISOR_LATCH
    jnz .done                   ; Setting the speed: nothing to print.
    cmp sil, 13                 ; Carriage return: we end lines ourselves.
    je .done
    cmp sil, 10
    je flush_line
    cmp word [r15 + G_LINE_LENGTH], LINE_SIZE
    jb .add_character
    push rsi
    push rsi
    call flush_line             ; Full: print what we have.
    pop rsi
    pop rsi
.add_character:
    movzx eax, word [r15 + G_LINE_LENGTH]
    mov [r15 + G_LINE + rax], sil
    inc eax
    mov [r15 + G_LINE_LENGTH], ax
    ret
.serial_line_control:
    mov [r15 + G_SERIAL_LCR], sil
    ret

; The PIC's setup: a command byte with ICW1, then three data bytes: the
; first vector (ICW2), the wiring (ICW3), the mode (ICW4). After that, a
; data byte is the mask. We only keep the vector and the mask.
.pic_command:
    test sil, PIC_ICW1
    jz .done                    ; Anything else, like "end of interrupt".
    mov byte [r15 + G_PIC_STEP], 1
    ret
.pic_data:
    movzx eax, byte [r15 + G_PIC_STEP]
    test eax, eax
    jz .pic_mask
    cmp eax, 1
    jne .pic_next_step
    mov [r15 + G_PIC_BASE], sil
.pic_next_step:
    inc eax
    cmp eax, 4                  ; After ICW4: done.
    jb .pic_store_step
    xor eax, eax
.pic_store_step:
    mov [r15 + G_PIC_STEP], al
    ret
.pic_mask:
    mov [r15 + G_PIC_MASK], sil
    ret

; The PIT: a command picks a channel; then its count comes as two bytes.
.pit_command:
    mov eax, esi
    shr eax, 6                  ; Bits 6-7: the channel.
    and eax, 3
    jz .pit_command_0
    cmp eax, 2
    jne .done
    mov byte [r15 + G_PIT2_BYTES], 0
    mov qword [r15 + G_PIT2_DONE], -1 ; A new mode stops the count.
    ret
.pit_command_0:
    mov byte [r15 + G_PIT0_BYTES], 0
    mov qword [r15 + G_PIT0_DONE], -1 ; A new mode stops the alarm.
    mov eax, esi
    shr eax, 1                  ; Bits 1-3: the mode.
    and eax, 7
    mov [r15 + G_PIT0_MODE], al
    ret
.pit_channel_0:
    ; Two bytes mean the timer is set. In mode 2 we don't use the count:
    ; every such guest ticks once a millisecond, Ark's old rate. In mode 0
    ; the count says when its one alarm goes off.
    movzx eax, byte [r15 + G_PIT0_BYTES]
    cmp eax, 1
    ja .done
    mov [r15 + G_PIT0_COUNT + rax], sil ; Low byte first, then high.
    inc eax
    mov [r15 + G_PIT0_BYTES], al
    cmp eax, 2
    jne .done
    cmp byte [r15 + G_PIT0_MODE], 0
    jne .done
    movzx edi, word [r15 + G_PIT0_COUNT]
    call pit_deadline
    mov [r15 + G_PIT0_DONE], rax
    ret
.pit_channel_2:
    movzx eax, byte [r15 + G_PIT2_BYTES]
    cmp eax, 1
    ja .done
    mov [r15 + G_PIT2_COUNT + rax], sil ; Low byte first, then high.
    inc eax
    mov [r15 + G_PIT2_BYTES], al
    cmp eax, 2
    jne .done
    movzx edi, word [r15 + G_PIT2_COUNT]
    call pit_deadline
    mov [r15 + G_PIT2_DONE], rax
    ret
.system_control:
    mov [r15 + G_PORT_61], sil
.done:
    ret

; pit_deadline(edi = a PIT count) -> rax: the TSC when a count written
; now runs out. The high byte starts it, so it's done count / PIT_FREQUENCY
; seconds from now, in TSC cycles: count * cycles per ms * 1000 /
; PIT_FREQUENCY. A count of 0 means 65,536, as on the real chip.
pit_deadline:
    mov eax, edi
    test eax, eax
    jnz .counted
    mov eax, 65536
.counted:
    imul rax, [timer_tsc_per_ms]
    imul rax, rax, 1000
    xor edx, edx
    mov ecx, PIT_FREQUENCY
    div rcx
    mov rcx, rax
    rdtsc
    shl rdx, 32
    or rax, rdx
    add rax, rcx
    ret

; port_read(edi = port; r15 = guest) -> eax: in, acted out.
port_read:
    cmp edi, COM1_LINE_STATUS
    je .serial_ready
    cmp edi, COM1_LINE_CONTROL
    je .serial_line_control
    cmp edi, PIC1_DATA
    je .pic_mask
    cmp edi, SYSTEM_CONTROL
    je .system_control
    cmp edi, PIC1_COMMAND
    je .zero
    mov eax, -1                 ; Any other port, PCI included: all ones,
    ret                         ; "nothing here".
.serial_ready:
    mov eax, COM1_READY
    ret
.serial_line_control:
    movzx eax, byte [r15 + G_SERIAL_LCR]
    ret
.pic_mask:
    movzx eax, byte [r15 + G_PIC_MASK]
    ret
.system_control:
    ; What it wrote, plus channel 2's output: set once it has counted down.
    rdtsc
    shl rdx, 32
    or rax, rdx
    cmp rax, [r15 + G_PIT2_DONE]
    movzx eax, byte [r15 + G_PORT_61]
    jb .not_done                ; (movzx keeps the flags.)
    or eax, CHANNEL_2_OUTPUT
.not_done:
    ret
.zero:
    xor eax, eax
    ret

section .rodata

hypervisor_guest: db "hypervisor: guest "
hypervisor_guest_length equ $ - hypervisor_guest
stopped_message: db " stopped: "
stopped_message_length equ $ - stopped_message
line_start: db "[guest "
line_start_length equ $ - line_start
line_middle: db "] "
line_middle_length equ $ - line_middle
space: db " "

unexpected_message: db "it caused an exit we don't handle, reason"
unexpected_message_length equ $ - unexpected_message
halted_message: db "it halted with interrupts off"
halted_message_length equ $ - halted_message
cr_refused_message: db "it changed a CR0 or CR4 bit VT-x needs, qualification"
cr_refused_message_length equ $ - cr_refused_message
triple_fault_message: db "it crashed (triple fault)"
triple_fault_message_length equ $ - triple_fault_message
ept_violation_message: db "it reached for memory it doesn't have, at"
ept_violation_message_length equ $ - ept_violation_message
entry_failed_message: db "the CPU refused its state, reason"
entry_failed_message_length equ $ - entry_failed_message
string_io_message: db "it used ins or outs, which we don't support, qualification"
string_io_message_length equ $ - string_io_message
