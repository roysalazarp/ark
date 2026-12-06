; The Ark hypervisor: runs many Arkos machines ("guests") on one computer.
;
; Each guest is a customer's Ark image. It runs any code it likes, at full
; speed, but in its own memory: VT-x's EPT (vmx.asm) maps only its pages, so
; it can't see another guest's memory, or ours. It can't touch real devices
; either: every I/O port exits, and we act out the few Arkos needs
; (exits.asm).
;
; Like a cloud machine, each guest has a size, which its app chose with
; ARK_APP_RESOURCES (include/ark/platform.h): its memory, and its share of a
; CPU core in whole percents (1 to 100). Its image carries that in a header. We launch guests while
; the machine has room for what they ask: memory.asm hands out the RAM, and
; the shares may add up to one core. The scheduler (scheduler.asm) holds
; each guest to its share, and counts what each one uses.
;
; It boots like Arkos: the same boot sector (boot.asm) loads it at 0x10000
; and jumps here in 64-bit mode. It reuses Arkos's serial port, exception
; handlers, IDT and timer (src/metal/shared/, shared with Arkos).
;
; For now:
;   - the guests' images are built in (guests.asm), not loaded from a disk
;     or the network
;   - only the first CPU core runs, and runs every guest
;   - guests get no network card: their PCI bus is empty
;   - our own memory isn't protected from ourselves the way Arkos's
;     paging_init does it; only the guests are kept out of it

[bits 64]

%include "hypervisor.inc"

extern serial_init              ; In src/metal/shared/.
extern serial_write
extern serial_write_hex
extern serial_newline
extern platform_log
extern exceptions_init
extern timer_init
extern timer_tick_every_ms
extern idt_load
extern timer_tsc_per_ms
extern vmx_init                 ; In vmx.asm.
extern guest_create
extern memory_init              ; In memory.asm.
extern alloc_page
extern free_large_pages
extern schedule                 ; In scheduler.asm.
extern current_index
extern guest_images             ; In guests.asm.
extern guest_image_count
extern program_bss_start         ; Set by program.ld.
extern program_bss_end

global start
global stack_guard              ; For exceptions.asm.
global host_stack_top
global guests
global guest_count
global write_decimal

STACK_SIZE equ 64 * 1024

section .text.start progbits alloc exec nowrite align=16

start: WAIT_FOR_DEBUGGER           ; Only when debugging: see debugger.inc.
    ; Zero the BSS and move to our stack, as Arkos does.
    cld
    mov rdi, program_bss_start
    mov rcx, program_bss_end
    sub rcx, rdi
    xor eax, eax
    rep stosb
    mov rsp, host_stack_top

    call serial_init
    mov rdi, hello_message
    mov rsi, hello_message_length
    call platform_log

    ; Our exception handlers and timer, from Arkos. Interrupts stay off
    ; (cli): the timer only comes in through VM exits and the scheduler.
    call exceptions_init
    call timer_init
    call timer_tick_every_ms    ; Our scheduler's tick: once a millisecond.
    call idt_load

    ; SSE on, so fxsave and fxrstor can swap the guests' SSE registers.
    mov rax, cr0
    and rax, ~(1 << 2)          ; CR0.EM off.
    or rax, 1 << 1              ; CR0.MP on.
    mov cr0, rax
    mov rax, cr4
    or rax, (1 << 9) | (1 << 10); CR4.OSFXSR + OSXMMEXCPT.
    mov cr4, rax
    fninit

    call vmx_init
    test rax, rax
    jz halt_forever
    call memory_init

    ; --- Launch every guest that fits ---
    ; guests.asm lists each image with how many copies to launch.
    mov qword [cpu_left], CORE_PERCENT
    xor r12d, r12d              ; r12 = the image's index in the list.
.next_image:
    cmp r12, [guest_image_count]
    jae .all_launched
    imul rax, r12, 24           ; 24 bytes per image: address, length, copies.
    lea r13, [guest_images + rax]
    mov r14, [r13 + 16]         ; r14 = copies left to launch.
.next_copy:
    test r14, r14
    jz .image_done
    mov rdi, [r13]
    mov rsi, [r13 + 8]
    lea rdx, [r12 + 1]
    call launch_guest
    dec r14
    jmp .next_copy
.image_done:
    inc r12
    jmp .next_image

.all_launched:
    cmp qword [guest_count], 0
    jne .run
    mov rdi, no_guests_message
    mov rsi, no_guests_message_length
    call platform_log
    jmp halt_forever
.run:
    mov rdi, running_message
    mov rsi, running_message_length
    call platform_log

    ; The scheduler starts after the "current" guest: make that the last,
    ; so guest 1 goes first.
    mov rax, [guest_count]
    dec rax
    mov [current_index], rax
    jmp schedule

halt_forever:
    cli
    hlt
    jmp halt_forever

section .text

; launch_guest(rdi = image, rsi = its length, rdx = its number in guests.asm):
; read what the image asks for, and launch it as a guest if that fits in
; what's left. If not, say why and skip it.
launch_guest:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    sub rsp, 8
    mov r12, rdi                ; r12 = the image.
    mov r13, rsi                ; r13 = its length.
    mov rbp, rdx                ; rbp = its number in guests.asm.

    ; --- Its header: "ARKIMAGE", then where its ArkAppResources is ---
    cmp r13, IMAGE_HEADER_SIZE
    jb .no_header
    mov rax, 'ARKIMAGE'
    cmp [r12 + IMAGE_MAGIC_OFFSET], rax
    jne .no_header
    mov rax, [r12 + IMAGE_RESOURCES_OFFSET]
    sub rax, GUEST_PROGRAM_ADDRESS       ; Loaded address -> offset in the image.
    jb .no_header
    cmp rax, r13
    jae .no_header
    lea rdx, [rax + ARK_APP_RESOURCES_SIZE]
    cmp rdx, r13
    ja .no_header
    lea r14, [r12 + rax]        ; r14 = what it asks for.
    cmp r13, GUEST_PROGRAM_LIMIT
    ja .too_big

    ; --- Its memory: what the app asked for, plus 1 MiB for its program ---
    mov rax, [r14 + ARK_APP_RESOURCES_PERMANENT]
    mov rcx, [r14 + ARK_APP_RESOURCES_TRANSIENT]
    mov rdx, GUEST_MEMORY_LIMIT
    cmp rax, rdx                ; Each below 1 GiB first, so the sum can't
    ja .too_much_memory         ; overflow.
    cmp rcx, rdx
    ja .too_much_memory
    add rax, rcx
    add rax, GUEST_PROGRAM_RESERVE + LARGE_PAGE - 1
    and rax, ~(LARGE_PAGE - 1)  ; Whole 2 MiB pages.
    cmp rax, rdx
    ja .too_much_memory
    mov r15, rax                ; r15 = its memory size.

    ; --- Its share of the CPU ---
    mov rax, [r14 + ARK_APP_RESOURCES_CPU_PERCENT]
    test rax, rax
    jz .bad_cpu
    cmp rax, CORE_PERCENT
    ja .bad_cpu
    cmp rax, [cpu_left]
    ja .no_cpu

    ; --- Room for it ---
    cmp qword [guest_count], MAX_GUESTS
    jae .table_full
    call free_large_pages       ; Its pages, plus one for its small tables.
    mov rcx, r15
    shr rcx, 21
    inc rcx
    cmp rax, rcx
    jb .no_memory

    ; --- Launch it ---
    call alloc_page             ; Its struct.
    mov rbx, rax
    mov rax, [r14 + ARK_APP_RESOURCES_CPU_PERCENT]
    mov [rbx + G_CPU_SHARE], rax
    sub [cpu_left], rax
    ; Its budget per period, in TSC cycles: percent / 100 * PERIOD_MS ms.
    imul rax, [timer_tsc_per_ms]
    imul rax, rax, PERIOD_MS
    xor edx, edx
    mov ecx, CORE_PERCENT
    div rcx
    mov [rbx + G_BUDGET], rax
    mov rdi, rbx
    mov rsi, r12
    mov rdx, r13
    mov rcx, r15
    mov r8, [guest_count]
    inc r8
    call guest_create
    test rax, rax
    jz halt_forever             ; We checked there was room: our bug.
    mov rax, [guest_count]
    mov [guests + rax * 8], rbx
    inc qword [guest_count]

    ; "hypervisor: guest N (image K): X MiB of memory, Y% of a CPU core"
    mov rdi, guest_message
    mov rsi, guest_message_length
    call serial_write
    mov rdi, [rbx + G_NUMBER]
    call write_decimal
    mov rdi, image_message
    mov rsi, image_message_length
    call serial_write
    mov rdi, rbp
    call write_decimal
    mov rdi, sizes_message
    mov rsi, sizes_message_length
    call serial_write
    mov rdi, r15
    shr rdi, 20
    call write_decimal
    mov rdi, mib_message
    mov rsi, mib_message_length
    call serial_write
    mov rdi, [rbx + G_CPU_SHARE]
    call write_decimal
    mov rdi, percent_message
    mov rsi, percent_message_length
    call serial_write
    call serial_newline
    jmp .done

    ; --- Why not ---
.no_header:
    mov rdi, no_header_message
    mov rsi, no_header_message_length
    call refuse
    jmp .end_line
.too_big:
    mov rdi, too_big_message
    mov rsi, too_big_message_length
    call refuse
    jmp .end_line
.too_much_memory:
    mov rdi, too_much_memory_message
    mov rsi, too_much_memory_message_length
    call refuse
    jmp .end_line
.bad_cpu:
    mov rdi, bad_cpu_message
    mov rsi, bad_cpu_message_length
    call refuse
    jmp .end_line
.table_full:
    mov rdi, table_full_message
    mov rsi, table_full_message_length
    call refuse
    jmp .end_line
.no_cpu:
    ; "it asks for X% of a CPU core, and Y% is left"
    mov rdi, asks_message
    mov rsi, asks_message_length
    call refuse
    mov rdi, [r14 + ARK_APP_RESOURCES_CPU_PERCENT]
    call write_decimal
    mov rdi, cpu_left_message
    mov rsi, cpu_left_message_length
    call serial_write
    mov rdi, [cpu_left]
    call write_decimal
    mov rdi, left_message
    mov rsi, left_message_length
    call serial_write
    jmp .end_line
.no_memory:
    ; "it asks for X MiB, Y MiB are free"
    mov rdi, asks_message
    mov rsi, asks_message_length
    call refuse
    mov rdi, r15
    shr rdi, 20
    call write_decimal
    mov rdi, memory_free_message
    mov rsi, memory_free_message_length
    call serial_write
    call free_large_pages
    lea rdi, [rax * 2]
    call write_decimal
    mov rdi, free_message
    mov rsi, free_message_length
    call serial_write
.end_line:
    call serial_newline
.done:
    add rsp, 8
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; refuse(rdi = why, rsi = its length; rbp = image number): prints
; "hypervisor: not launching image K: why", without ending the line.
refuse:
    push rdi
    push rsi
    mov rdi, refuse_message
    mov rsi, refuse_message_length
    call serial_write
    mov rdi, rbp
    call write_decimal
    mov rdi, colon_message
    mov rsi, colon_message_length
    call serial_write
    pop rsi
    pop rdi
    jmp serial_write

; write_decimal(rdi = number): prints it in decimal, on the serial port.
write_decimal:
    sub rsp, 40                 ; Room for 20 digits, the most a qword has.
    lea rsi, [rsp + 32]         ; rsi = one past the last digit.
    mov rax, rdi
    mov ecx, 10
.next_digit:
    xor edx, edx
    div rcx                     ; rax = rax / 10, rdx = the digit.
    add dl, '0'
    dec rsi
    mov [rsi], dl
    test rax, rax
    jnz .next_digit
    mov rdi, rsi
    lea rsi, [rsp + 32]
    sub rsi, rdi                ; rsi = how many digits.
    call serial_write
    add rsp, 40
    ret

section .rodata

hello_message: db "hypervisor: hello"
hello_message_length equ $ - hello_message
no_guests_message: db "hypervisor: no guest fits on this machine"
no_guests_message_length equ $ - no_guests_message
guest_message: db "hypervisor: guest "
guest_message_length equ $ - guest_message
image_message: db " (image "
image_message_length equ $ - image_message
sizes_message: db "): "
sizes_message_length equ $ - sizes_message
mib_message: db " MiB of memory, "
mib_message_length equ $ - mib_message
percent_message: db "% of a CPU core"
percent_message_length equ $ - percent_message
running_message: db "hypervisor: running the guests, each in turn, each held to its share"
running_message_length equ $ - running_message
refuse_message: db "hypervisor: not launching image "
refuse_message_length equ $ - refuse_message
colon_message: db ": "
colon_message_length equ $ - colon_message
no_header_message: db "it has no Ark image header (ARK_APP_RESOURCES)"
no_header_message_length equ $ - no_header_message
too_big_message: db "its program is too big to load"
too_big_message_length equ $ - too_big_message
too_much_memory_message: db "it asks for more than 1 GiB of memory"
too_much_memory_message_length equ $ - too_much_memory_message
bad_cpu_message: db "its CPU share isn't between 1 and 100 percent"
bad_cpu_message_length equ $ - bad_cpu_message
table_full_message: db "the guest table is full"
table_full_message_length equ $ - table_full_message
asks_message: db "it asks for "
asks_message_length equ $ - asks_message
cpu_left_message: db "% of a CPU core, and "
cpu_left_message_length equ $ - cpu_left_message
left_message: db "% is left"
left_message_length equ $ - left_message
memory_free_message: db " MiB of memory, and "
memory_free_message_length equ $ - memory_free_message
free_message: db " MiB are free"
free_message_length equ $ - free_message

section .bss

alignb 8
guests:      resq MAX_GUESTS    ; Each guest's struct (memory.asm's pages).
guest_count: resq 1
cpu_left:    resq 1             ; Percent of the core not yet given out.

; Our only stack: boot, and every VM exit, start at its top. A page below it
; is called the guard page, for exceptions.asm's messages, but isn't
; unmapped yet.
alignb 4096
stack_guard: resb 4096
host_stack: resb STACK_SIZE
host_stack_top:
