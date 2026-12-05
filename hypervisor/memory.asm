; The machine's memory: finding all of it, and handing it out to guests.
;
; The BIOS's memory map (which boot.asm saved at 0x4000) says which RAM is
; free. memory_init keeps the free pieces above 2 MiB (below is ours: our
; code, our tables, the BIOS) as a list of ranges, cut to whole 2 MiB pages.
; Guests get their memory from there, one 2 MiB page at a time, from the
; top of RAM down. EPT maps each page separately, so a guest's memory needn't
; be one block: any free pages will do.
;
; Our own small tables (VMCS, EPT tables, guest structs) come from there too,
; in 4 KiB pages cut from a 2 MiB one.
;
; Nothing is given back yet: guests don't end, except by crashing.
;
; To touch all of that memory, we must map it. boot.asm's page tables stop
; at 1 GiB; memory_init adds the rest, in 1 GiB pages, up to 512 GiB. A CPU
; without 1 GiB pages (very old ones) only gets the first 1 GiB used.

[bits 64]

%include "hypervisor.inc"

extern platform_log             ; In serial.asm.
extern serial_write
extern serial_newline
extern write_decimal            ; In hypervisor.asm.

global memory_init
global alloc_large_page
global alloc_page
global free_large_pages

; The memory map boot.asm got from the BIOS. Must match boot.asm.
MEMORY_MAP_ADDRESS equ 0x4000
MEMORY_MAP_ENTRIES equ MEMORY_MAP_ADDRESS + 8
E820_ENTRY_SIZE    equ 24
E820_START         equ 0
E820_LENGTH        equ 8
E820_TYPE          equ 16
E820_EXTRA         equ 20
E820_FREE          equ 1

GIB          equ 1024 * MIB
BOOT_MAPPED  equ 1 * GIB        ; What boot.asm's page tables reach.
MAX_RAM      equ 512 * GIB      ; What one table of 1 GiB pages reaches.
BOOT_PDPT    equ 0x2000         ; boot.asm's level 3 table: 512 entries of 1 GiB.
PAGE_SIZE    equ 4096
PAGE_PRESENT_WRITABLE equ 3
PAGE_HUGE    equ 1 << 7         ; In a level 3 table: a whole 1 GiB page.
MAX_RANGES   equ 32             ; Free pieces we keep; more are ignored.
RANGE_SIZE   equ 16             ; Each: start, end (8 bytes each).

section .text

; memory_init(): find the free memory, map it, and say how much there is.
memory_init:
    push rbx
    push r12

    ; --- How far can we map? cpuid 0x80000001: edx bit 26 = 1 GiB pages. ---
    mov eax, 0x80000001
    cpuid
    mov r12, BOOT_MAPPED        ; r12 = the end of what we can use.
    test edx, 1 << 26
    jz .scan
    mov r12, MAX_RAM

    ; --- The free pieces of RAM, cut to whole 2 MiB pages ---
.scan:
    movzx ecx, word [MEMORY_MAP_ADDRESS] ; rcx = entries left.
    mov rsi, MEMORY_MAP_ENTRIES
    xor r9d, r9d                ; r9 = ranges kept.
    xor r10d, r10d              ; r10 = the end of the highest one.
.next_entry:
    test rcx, rcx
    jz .map
    cmp dword [rsi + E820_TYPE], E820_FREE
    jne .skip
    test dword [rsi + E820_EXTRA], 1
    jz .skip
    mov rax, [rsi + E820_START]
    mov r8, rax
    add r8, [rsi + E820_LENGTH] ; r8 = end
    jc .skip                    ; A broken entry that wraps around.
    mov rdx, LARGE_PAGE         ; start = max(start, 2 MiB), up to 2 MiB.
    cmp rax, rdx
    cmovb rax, rdx
    add rax, LARGE_PAGE - 1
    and rax, ~(LARGE_PAGE - 1)
    cmp r8, r12                 ; end = min(end, what we can map), down
    cmova r8, r12               ; to 2 MiB.
    and r8, ~(LARGE_PAGE - 1)
    cmp rax, r8
    jae .skip
    cmp r9, MAX_RANGES
    jae .skip
    mov rdx, r9
    shl rdx, 4                  ; * RANGE_SIZE
    mov [ranges + rdx], rax
    mov [ranges + rdx + 8], r8
    inc r9
    cmp r8, r10
    cmova r10, r8
.skip:
    add rsi, E820_ENTRY_SIZE
    dec rcx
    jmp .next_entry

    ; --- Map RAM above 1 GiB: one 1 GiB page per entry, each to itself ---
    ; Entry 0 stays boot.asm's 2 MiB pages. Device registers inside these
    ; GiBs (3-4 GiB) are safe: the BIOS's MTRRs keep them uncached, and we
    ; never touch them.
.map:
    mov [range_count], r9
    mov ecx, 1
    mov rax, GIB | PAGE_PRESENT_WRITABLE | PAGE_HUGE
.next_gib:
    mov rdx, rcx
    shl rdx, 30                 ; rdx = where this GiB starts.
    cmp rdx, r10
    jae .mapped
    mov [BOOT_PDPT + rcx * 8], rax
    add rax, GIB
    inc ecx
    cmp ecx, 512
    jb .next_gib
.mapped:
    mov rax, cr3                ; Writing cr3 empties the CPU's cache of
    mov cr3, rax                ; page table entries.

    ; "hypervisor: N MiB of memory for guests"
    mov rdi, memory_message
    mov rsi, memory_message_length
    call serial_write
    call free_large_pages
    lea rdi, [rax * 2]          ; 2 MiB pages -> MiB.
    call write_decimal
    mov rdi, memory_end_message
    mov rsi, memory_end_message_length
    call serial_write
    call serial_newline
    cmp r12, BOOT_MAPPED
    jne .done
    mov rdi, no_huge_pages_message
    mov rsi, no_huge_pages_message_length
    call platform_log
.done:
    pop r12
    pop rbx
    ret

; free_large_pages() -> rax: how many 2 MiB pages are still free.
free_large_pages:
    xor eax, eax
    mov rcx, [range_count]
    mov rsi, ranges
.next:
    test rcx, rcx
    jz .done
    mov rdx, [rsi + 8]
    sub rdx, [rsi]
    shr rdx, 21                 ; / LARGE_PAGE
    add rax, rdx
    add rsi, RANGE_SIZE
    dec rcx
    jmp .next
.done:
    ret

; alloc_large_page() -> rax: a free 2 MiB page (not zeroed), or 0 if none is
; left. Takes the top page of the highest range that has one.
alloc_large_page:
    mov rcx, [range_count]
.next:
    test rcx, rcx
    jz .none
    dec rcx
    mov rdx, rcx
    shl rdx, 4                  ; * RANGE_SIZE
    mov rax, [ranges + rdx + 8] ; end
    cmp rax, [ranges + rdx]     ; start
    jbe .next                   ; Empty.
    sub rax, LARGE_PAGE
    mov [ranges + rdx + 8], rax
    ret
.none:
    xor eax, eax
    ret

; alloc_page() -> rax: a 4 KiB page of zeros, or 0 if memory ran out.
; Changes rax, rcx, rdx, rdi only.
alloc_page:
    cmp qword [small_pages_left], 0
    jne .take
    call alloc_large_page
    test rax, rax
    jz .done
    mov [small_pages_next], rax
    mov qword [small_pages_left], LARGE_PAGE / PAGE_SIZE
.take:
    mov rax, [small_pages_next]
    add qword [small_pages_next], PAGE_SIZE
    dec qword [small_pages_left]
    mov rdx, rax
    mov rdi, rax
    mov ecx, PAGE_SIZE / 8
    xor eax, eax
    cld
    rep stosq
    mov rax, rdx
.done:
    ret

section .rodata

memory_message: db "hypervisor: "
memory_message_length equ $ - memory_message
memory_end_message: db " MiB of memory for guests"
memory_end_message_length equ $ - memory_end_message
no_huge_pages_message: db "hypervisor: this CPU has no 1 GiB pages, so only memory below 1 GiB is used"
no_huge_pages_message_length equ $ - no_huge_pages_message

section .bss

alignb 8
ranges:           resb MAX_RANGES * RANGE_SIZE
range_count:      resq 1
small_pages_next: resq 1        ; The next 4 KiB page for alloc_page...
small_pages_left: resq 1        ; ...and how many are left in its 2 MiB page.
