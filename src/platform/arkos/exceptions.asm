; CPU exceptions: what happens when code does something the CPU refuses,
; like dividing by zero, running an invalid instruction, or touching memory
; that isn't in the page tables (a "page fault").
;
; The CPU then looks up a handler for that exception in the IDT (interrupt
; descriptor table) and jumps to it. Without one, it gives up and the machine
; resets, with no message. Our handler prints what went wrong and where,
; then stops the machine. Every exception is fatal for now.
;
; Three tables make this work:
;   GDT  The segment table. We replace the boot sector's with one that also
;        has an entry for the TSS.
;   TSS  Holds the address of an emergency stack ("IST1", for interrupt
;        stack table). The CPU switches to it before running our handler,
;        so the handler still works when the fault happened because the
;        normal stack overflowed.
;   IDT  One entry per exception: where its handler is, and to use IST1.

[bits 64]

extern serial_write
extern serial_write_cstr
extern serial_write_hex
extern serial_newline
extern stack_guard              ; In kernel.asm: the unmapped page below the stack.

global exceptions_init

KERNEL_CODE_SELECTOR equ gdt.code - gdt ; Selector = the entry's offset in the GDT.
TSS_SELECTOR         equ gdt.tss - gdt

TSS_SIZE        equ 104         ; The 64-bit TSS is 104 bytes.
TSS_IST1        equ 36          ; Offset of the IST1 stack address in it.
TSS_IOMAP_BASE  equ 102         ; Offset of the I/O permission map...
TSS_TYPE        equ 0x89        ; Present + "available 64-bit TSS".

EXCEPTION_COUNT equ 32          ; Vectors 0-31 are the CPU's exceptions.
IDT_ENTRIES     equ 256         ; The rest are for device interrupts, later.
IDT_ENTRY_SIZE  equ 16
INTERRUPT_GATE  equ 0x8E        ; Present, ring 0, interrupt gate.
IST1            equ 1

PAGE_FAULT      equ 14
PAGE_SIZE       equ 4096
EMERGENCY_STACK_SIZE equ 16 * 1024

section .text

; exceptions_init(): load our GDT, TSS and IDT.
exceptions_init:

    ; --- TSS ---
    ; IST1 = the top of the emergency stack (stacks grow down).
    mov rax, emergency_stack_top
    mov [tss + TSS_IST1], rax
    ; No I/O permission map: point past the end of the TSS.
    mov word [tss + TSS_IOMAP_BASE], TSS_SIZE

    ; The TSS's GDT entry is 16 bytes, with its address split into pieces
    ; (an old layout, kept for compatibility). Build it from tss's address:
    ;   bits  0-15  size - 1          bits 40-47  type
    ;   bits 16-39  address 0-23      bits 56-63  address 24-31
    ;   next 8 bytes: address 32-63
    mov rax, tss
    mov rdx, TSS_SIZE - 1
    mov rcx, rax
    and rcx, 0xFFFFFF           ; Address bits 0-23...
    shl rcx, 16                 ; ...go in bits 16-39.
    or rdx, rcx
    mov rcx, TSS_TYPE
    shl rcx, 40
    or rdx, rcx
    mov rcx, rax
    shr rcx, 24
    and rcx, 0xFF               ; Address bits 24-31...
    shl rcx, 56                 ; ...go in bits 56-63.
    or rdx, rcx
    mov [gdt.tss], rdx
    shr rax, 32                 ; Address bits 32-63.
    mov [gdt.tss + 8], rax

    ; --- GDT ---
    lgdt [gdt_pointer]
    ; The CPU keeps using the old code segment until cs is reloaded. A "far
    ; return" is the way to do that in 64-bit mode: it pops the address to
    ; jump to, then the new cs.
    push KERNEL_CODE_SELECTOR
    lea rax, [rel .reloaded]
    push rax
    retfq
.reloaded:
    mov ax, TSS_SELECTOR
    ltr ax                      ; Load the TSS: this turns on IST1.

    ; --- IDT ---
    ; Each 16-byte entry also has the handler's address split into pieces:
    ;   bytes 0-1  address 0-15     byte  5     type (INTERRUPT_GATE)
    ;   bytes 2-3  code selector    bytes 6-7   address 16-31
    ;   byte  4    which IST stack  bytes 8-11  address 32-63
    mov rsi, exception_handlers
    mov rdi, idt
    xor ecx, ecx
.next_entry:
    mov rax, [rsi + rcx * 8]    ; rax = this exception's handler.
    mov [rdi], ax
    mov word [rdi + 2], KERNEL_CODE_SELECTOR
    mov byte [rdi + 4], IST1
    mov byte [rdi + 5], INTERRUPT_GATE
    shr rax, 16
    mov [rdi + 6], ax
    shr rax, 16
    mov [rdi + 8], eax
    add rdi, IDT_ENTRY_SIZE
    inc ecx
    cmp ecx, EXCEPTION_COUNT
    jb .next_entry

    lidt [idt_pointer]
    ret

; --- Handlers ------------------------------------------------------------------

; One small entry point per exception. The CPU has already switched to the
; emergency stack and pushed: ss, rsp, rflags, cs, rip (where it happened),
; and, for some exceptions only, an error code. To make every one look the
; same, the others push a 0 in its place. Then each pushes its number.
;
; Which exceptions come with an error code: 8, 10-14, 17, 21, 29, 30.
%define HAS_ERROR_CODE(n) ((n) == 8 || ((n) >= 10 && (n) <= 14) || (n) == 17 || (n) == 21 || (n) == 29 || (n) == 30)

%assign i 0
%rep EXCEPTION_COUNT
exception_%[i]:
%if !HAS_ERROR_CODE(i)
    push 0
%endif
    push i
    jmp exception_common
%assign i i + 1
%endrep

; What the stack looks like in exception_common, from rsp up:
FRAME_VECTOR equ 0
FRAME_ERROR  equ 8
FRAME_RIP    equ 16
FRAME_RSP    equ 40

; Print what happened, then stop. Prints, for example:
;   ark os: CPU exception 14, page fault
;     rip    0000000000010293
;     rsp    0000000000017FF8
;     error  0000000000000002
;     cr2    0000000000017FF8  stack overflow
exception_common:
    mov rbx, rsp                ; rbx = the frame. Kept across our calls.

    mov rdi, exception_message
    call serial_write_cstr
    mov rax, [rbx + FRAME_VECTOR]
    mov rdi, [exception_names + rax * 8]
    call serial_write_cstr
    call serial_newline

    mov rdi, rip_label
    mov rsi, [rbx + FRAME_RIP]
    call print_field
    mov rdi, rsp_label
    mov rsi, [rbx + FRAME_RSP]
    call print_field
    mov rdi, error_label
    mov rsi, [rbx + FRAME_ERROR]
    call print_field

    ; For a page fault, cr2 holds the address that couldn't be reached.
    cmp qword [rbx + FRAME_VECTOR], PAGE_FAULT
    jne .halt
    mov rdi, cr2_label
    mov rsi, cr2
    mov r12, rsi                ; r12 = the address. Kept across our calls.
    call print_field_without_newline

    ; Name the two most common causes.
    mov rdi, null_pointer_message
    cmp r12, PAGE_SIZE          ; In the first page: a NULL pointer, used.
    jb .explain
    mov rdi, stack_overflow_message
    mov rax, r12
    sub rax, stack_guard        ; In the guard page: the stack ran out.
    cmp rax, PAGE_SIZE
    jb .explain
    jmp .end_line
.explain:
    call serial_write_cstr
.end_line:
    call serial_newline

.halt:
    cli
    hlt
    jmp .halt

; print_field(rdi = label, rsi = value): prints "  label  value", then a new line.
print_field:
    call print_field_without_newline
    jmp serial_newline

print_field_without_newline:
    push rsi                    ; Keep the value while we print the label.
    call serial_write_cstr
    pop rdi
    jmp serial_write_hex

section .rodata

exception_message:      db "ark os: CPU exception ", 0
rip_label:              db "  rip    ", 0
rsp_label:              db "  rsp    ", 0
error_label:            db "  error  ", 0
cr2_label:              db "  cr2    ", 0
null_pointer_message:   db "  NULL pointer", 0
stack_overflow_message: db "  stack overflow", 0

; The handlers' addresses, in order, for exceptions_init.
align 8
exception_handlers:
%assign i 0
%rep EXCEPTION_COUNT
    dq exception_%[i]
%assign i i + 1
%endrep

; Each exception's number and name, for the message.
exception_names:
%assign i 0
%rep EXCEPTION_COUNT
    dq exception_name_%[i]
%assign i i + 1
%endrep

exception_name_0:  db "0, divide error", 0
exception_name_1:  db "1, debug", 0
exception_name_2:  db "2, non-maskable interrupt", 0
exception_name_3:  db "3, breakpoint", 0
exception_name_4:  db "4, overflow", 0
exception_name_5:  db "5, bound range exceeded", 0
exception_name_6:  db "6, invalid opcode", 0
exception_name_7:  db "7, device not available", 0
exception_name_8:  db "8, double fault", 0
exception_name_9:  db "9, coprocessor segment overrun", 0
exception_name_10: db "10, invalid TSS", 0
exception_name_11: db "11, segment not present", 0
exception_name_12: db "12, stack-segment fault", 0
exception_name_13: db "13, general protection fault", 0
exception_name_14: db "14, page fault", 0
exception_name_15: db "15, reserved", 0
exception_name_16: db "16, x87 floating-point error", 0
exception_name_17: db "17, alignment check", 0
exception_name_18: db "18, machine check", 0
exception_name_19: db "19, SIMD floating-point error", 0
exception_name_20: db "20, virtualization exception", 0
exception_name_21: db "21, control protection", 0
exception_name_22: db "22, reserved", 0
exception_name_23: db "23, reserved", 0
exception_name_24: db "24, reserved", 0
exception_name_25: db "25, reserved", 0
exception_name_26: db "26, reserved", 0
exception_name_27: db "27, reserved", 0
exception_name_28: db "28, hypervisor injection", 0
exception_name_29: db "29, VMM communication", 0
exception_name_30: db "30, security exception", 0
exception_name_31: db "31, reserved", 0

; The three tables. exceptions_init fills them in, then paging_init (in
; kernel.asm) makes these pages read-only. Otherwise a bug that lets someone
; write to memory could point an IDT entry, or the emergency stack, at code
; or data of their own. kernel.ld gives this section whole pages of its own.
; The CPU itself writes to the GDT only to set an entry's "accessed" or
; "busy" flag when the entry is first used. Read-only, that write would
; fault, so every entry gets its flag before paging_init runs: the code
; entry starts with it, and ltr sets the TSS entry's.
section .ro_after_init progbits alloc noexec write align=4096

; The new GDT. Same code segment as the boot sector's, plus the TSS entry,
; which exceptions_init fills in (its address can only be split at run time).
align 16
gdt:
    dq 0                        ; Entry 0 must be empty.
.code:
    ; Present, ring 0, code, executable, the "L" bit (64-bit), and
    ; "accessed" (bit 40).
    dq (1 << 47) | (1 << 44) | (1 << 43) | (1 << 53) | (1 << 40)
.tss:
    dq 0, 0                     ; 16 bytes, filled in by exceptions_init.
.end:

gdt_pointer:
    dw gdt.end - gdt - 1        ; Size of the table minus 1.
    dq gdt                      ; Its address.

idt_pointer:
    dw IDT_ENTRIES * IDT_ENTRY_SIZE - 1
    dq idt

; times ... db 0, not resb: this section is stored in the file, like .data.
align 16
tss: times TSS_SIZE db 0

align 16
idt: times IDT_ENTRIES * IDT_ENTRY_SIZE db 0 ; Entries we don't fill stay 0: "not present".

section .bss

alignb 16
emergency_stack: resb EMERGENCY_STACK_SIZE
emergency_stack_top:
