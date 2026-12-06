; The IDT (interrupt descriptor table): where the CPU looks up which code
; to run for each signal number ("vector"), 0 to 255. It's shared:
;   0-31   the CPU's exceptions, like a page fault (exceptions.asm)
;   32     the millisecond timer (timer.asm)
;   39     the PIC's spurious interrupt, ignored (timer.asm)
;   the rest, other devices later, like the network card
; Each of those files points its own entries at its handlers with
; idt_set_gate, then main.asm loads the table with idt_load. Entries
; nobody sets stay 0, which means "not present": a signal for one of them
; is itself an exception.

[bits 64]

global idt_set_gate
global idt_load

IDT_ENTRIES    equ 256
IDT_ENTRY_SIZE equ 16
INTERRUPT_GATE equ 0x8E         ; Present, ring 0, interrupt gate.

section .text

; idt_set_gate(rdi = vector, rsi = handler, rdx = IST stack, 0 for none):
; point one IDT entry at a handler. Only before paging_init, which makes
; the IDT read-only, and after exceptions_init has loaded the GDT.
; Each 16-byte entry has the handler's address split into pieces:
;   bytes 0-1  address 0-15     byte  5     type (INTERRUPT_GATE)
;   bytes 2-3  code selector    bytes 6-7   address 16-31
;   byte  4    which IST stack  bytes 8-11  address 32-63
; An interrupt gate turns interrupts off while the handler runs (iretq
; turns them back on), so a handler is never interrupted by another.
idt_set_gate:
    shl rdi, 4                  ; * IDT_ENTRY_SIZE (16).
    add rdi, idt
    mov rax, rsi
    mov [rdi], ax
    mov cx, cs                  ; The code segment we run in: the program's.
    mov [rdi + 2], cx
    mov [rdi + 4], dl
    mov byte [rdi + 5], INTERRUPT_GATE
    shr rax, 16
    mov [rdi + 6], ax
    shr rax, 16
    mov [rdi + 8], eax
    ret

; idt_load(): tell the CPU where the table is. Entries set afterwards
; count too: the CPU reads the table each time a signal comes.
idt_load:
    lidt [idt_pointer]
    ret

; Made read-only by paging_init (in arkos/main.asm), like the GDT and TSS: see
; the note above exceptions.asm's tables.
section .ro_after_init progbits alloc noexec write align=16

idt_pointer:
    dw IDT_ENTRIES * IDT_ENTRY_SIZE - 1 ; Size of the table minus 1.
    dq idt                              ; Its address.

; times ... db 0, not resb: this section is stored in the file, like .data.
align 16
idt: times IDT_ENTRIES * IDT_ENTRY_SIZE db 0
