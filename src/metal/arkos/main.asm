; Arkos: where it starts (start), and its update loop.
;
; The boot sector loads this at 0x10000, already in 64-bit mode, and calls
; start. The app (app.c and the modules) is linked into the same file,
; so we call ark_app_update directly, like any C function.
;
; For now it:
;   1. Clears the BSS (zeroed globals) and moves to its own stack.
;   2. Sets up the serial port, so the app can log, and picks a random
;      stack canary for the app's C code.
;   3. Sets up handlers for CPU exceptions (exceptions.asm), and a guard
;      page below the stack, so crashes print what went wrong. Measures the
;      CPU's cycle counter and sets up the timer that wakes it (timer.asm).
;   4. Sets up the network card (virtio_net.asm), if there is one. Nothing
;      uses it yet.
;   5. Turns on SSE, which compiled C code may use.
;   6. Gives the app its permanent and transient memory: as much as it
;      asked for with ARK_APP_RESOURCES (include/ark/platform.h).
;   7. Calls ark_app_update in a loop, with the time in ArkInput.now_ms and
;      no events yet. In between, the CPU sleeps until the time the app
;      asked for in ArkOutput.wake_at_ms.
;
; Calling C: the System V convention, which GCC uses.
;   - Arguments go in rdi, rsi, rdx, rcx, r8, r9 (in that order).
;   - The callee may overwrite rax, rcx, rdx, rsi, rdi, r8-r11.
;     It must keep rbx, rbp, r12-r15 and rsp as they were.
;   - rsp must be a multiple of 16 right before the call instruction.
; The functions below follow the same rules, so C could call them too.

[bits 64]

; The app's structs as offsets and sizes. build_arkos.sh generates this file
; from include/ark/platform.h (see generate/platform_inc.c).
%include "platform.inc"

; The memory map the boot sector got from the BIOS. Must match boot.asm.
;   0x4000: 2-byte count of entries
;   0x4008: the entries, 24 bytes each
MEMORY_MAP_ADDRESS equ 0x4000
MEMORY_MAP_ENTRIES equ MEMORY_MAP_ADDRESS + 8
E820_ENTRY_SIZE    equ 24
E820_START         equ 0        ; Offsets inside one entry.
E820_LENGTH        equ 8
E820_TYPE          equ 16
E820_EXTRA         equ 20
E820_FREE          equ 1        ; Type: free RAM.

MIB equ 1024 * 1024
LOW_MEMORY_END        equ 1 * MIB    ; Below: BIOS leftovers and Arkos.
MAPPED_MEMORY_END     equ 1024 * MIB ; boot.asm's page tables stop here.

; Paging. Must match boot.asm.
BOOT_TABLES_START equ 0x1000    ; boot.asm's three page tables: PML4, PDPT, PD.
BOOT_TABLES_END   equ 0x4000
BOOT_PDPT_ADDRESS equ 0x2000    ; The level 3 table: 512 entries of 1 GiB.
BOOT_PD_ADDRESS equ 0x3000      ; The level 2 table: 512 entries of 2 MiB.
PAGE_SIZE       equ 4096
LARGE_PAGE_SIZE equ 2 * MIB
PAGE_PRESENT    equ 1 << 0
PAGE_WRITABLE   equ 1 << 1
PAGE_WRITE_THROUGH equ 1 << 3   ; With PAGE_NO_CACHE: "uncached", for
PAGE_NO_CACHE   equ 1 << 4      ; device registers (see paging_init).
PAGE_HUGE       equ 1 << 7      ; In a level 2 table: a whole 2 MiB page.
PAGE_NO_EXECUTE equ 1 << 63     ; Only works once EFER.NXE is on.
PD_ENTRIES      equ 512

; The BIOS puts devices' registers (like the network card's) in the last
; GiB below 4 GiB, above the RAM. paging_init maps that GiB too.
; Must match virtio_net.asm.
DEVICE_WINDOW_START equ 3 * 1024 * MIB
DEVICE_WINDOW_PDPT_ENTRY equ 3  ; Each level 3 entry covers 1 GiB.

EFER     equ 0xC0000080         ; A model-specific register (rdmsr/wrmsr).
EFER_NXE equ 1 << 11            ; Turns on PAGE_NO_EXECUTE.

STACK_SIZE         equ 64 * 1024
MAX_SENDS_PER_TICK equ 1024     ; Same as the Linux platform.

extern ark_app_update           ; In app.c.
extern ark_app_resources        ; In app.c too: ARK_APP_RESOURCES.
extern exceptions_init          ; In exceptions.asm.
extern serial_init              ; In serial.asm.
extern timer_init               ; In timer.asm.
extern timer_now_ms
extern timer_arm
extern timer_ticks
extern idt_load                 ; In idt.asm.
extern platform_log
extern virtio_net_init          ; In virtio_net.asm.

global stack_guard              ; For exceptions.asm, to spot a stack overflow.
extern program_bss_start         ; Set by program.ld.
extern program_bss_end
extern program_text_start        ; Also set by program.ld, all on page boundaries.
extern program_text_end
extern program_rodata_start
extern program_rodata_end
extern program_ro_after_init_start
extern program_ro_after_init_end

; program.ld puts .text.start first, at 0x10000, where the boot sector jumps.
section .text.start progbits alloc exec nowrite align=16

global start
start:
    jmp short main       ; Over the header: it's data, not code.

; The image header, at a fixed place: 8 bytes into the image. The Ark
; hypervisor reads it before it starts Arkos as a guest, to know how
; much memory and CPU the app asked for. The address of ark_app_resources
; is where it is once loaded at 0x10000; the hypervisor subtracts 0x10000
; to find it in the image. Must match src/metal/hypervisor/hypervisor.inc.
    times 8 - ($ - start) db 0
image_header:
    db "ARKIMAGE"               ; Says: this is an Ark image with a header.
    dq ark_app_resources

main: WAIT_FOR_DEBUGGER            ; Only when debugging: see debugger.inc.

; --- 1. BSS and stack ---------------------------------------------------------

    ; The disk image holds code and data, but not the BSS: globals that start
    ; as zero, like our stack and the app's structs. Zero that memory now.
    ; rep stosb: store al at [rdi], rcx times.
    cld
    mov rdi, program_bss_start
    mov rcx, program_bss_end
    sub rcx, rdi
    xor eax, eax
    rep stosb

    ; The boot sector's stack (below 0x7C00) is small, and the app may need
    ; a lot. Use ours. It grows down, so start at its top. stack_top is a
    ; multiple of 16, so rsp is aligned for calls into C.
    mov rsp, stack_top

; --- 2. Serial port and stack canary -------------------------------------------

    call serial_init
    mov rdi, hello_message
    mov rsi, hello_message_length
    call platform_log

    ; Before any C code runs: its functions check this value as they return.
    call stack_canary_init

; --- 3. Exceptions, the timer and the stack guard -----------------------------

    call exceptions_init        ; Sets IDT entries 0-31...
    call timer_init             ; ...and this one 32. Both before paging_init,
    call idt_load               ; which makes the IDT read-only.
    call paging_init

; --- 4. Network card -------------------------------------------------------------

    ; After paging_init, which maps the device window where the card's
    ; registers are. It says on the serial port what it found. Arkos runs
    ; without a card too.
    call virtio_net_init

; --- 5. SSE -------------------------------------------------------------------

    ; GCC uses the SSE registers (xmm0-15) for copying memory and for floats.
    ; They start switched off, and the first SSE instruction would crash.
    mov rax, cr0
    and rax, ~(1 << 2)          ; CR0.EM off: there is a real FPU, don't fake it.
    or rax, 1 << 1              ; CR0.MP on: needed for the FPU's wait instruction.
    mov cr0, rax
    mov rax, cr4
    or rax, (1 << 9) | (1 << 10); CR4.OSFXSR + OSXMMEXCPT: Arkos handles SSE.
    mov cr4, rax
    fninit                      ; Put the FPU in its standard starting state.

; --- 6. App memory ------------------------------------------------------------

    ; As much as the app asked for: r12 permanent, r13 transient. Both stay
    ; below 1 GiB, so their sum can't overflow, and find_app_memory says no
    ; if it doesn't fit.
    mov r12, [ark_app_resources + ARK_APP_RESOURCES_PERMANENT]
    mov r13, [ark_app_resources + ARK_APP_RESOURCES_TRANSIENT]
    mov rax, MAPPED_MEMORY_END
    cmp r12, rax
    ja .no_memory
    cmp r13, rax
    ja .no_memory
    lea rdi, [r12 + r13]
    call find_app_memory        ; rax = where the app's memory starts, or 0.
    test rax, rax
    jnz .found
.no_memory:
    mov rdi, no_memory_message
    mov rsi, no_memory_message_length
    call platform_log
    jmp halt_forever
.found:
    ; The app expects both blocks to start as zeros.
    mov rdi, rax
    lea rcx, [r12 + r13]
    mov rbx, rax                ; rbx survives the rep stosb (and C calls).
    xor eax, eax
    rep stosb

    ; Fill in ArkAppMemory. is_initialized and config (no endpoints yet)
    ; stay zero from the BSS clear.
    mov rdi, app_memory
    mov [rdi + ARK_APP_MEMORY_PERMANENT], rbx
    mov [rdi + ARK_APP_MEMORY_PERMANENT_SIZE], r12
    lea rax, [rbx + r12]
    mov [rdi + ARK_APP_MEMORY_TRANSIENT], rax
    mov [rdi + ARK_APP_MEMORY_TRANSIENT_SIZE], r13
    mov qword [rdi + ARK_APP_MEMORY_LOG], platform_log

; --- 7. The update loop --------------------------------------------------------

    ; ArkInput: no events yet. ArkOutput: where the app may put sends and
    ; connects. Nothing carries them out yet, so they're dropped each tick.
    mov rdi, app_output
    mov qword [rdi + ARK_OUTPUT_SENDS], sends
    mov qword [rdi + ARK_OUTPUT_SEND_CAPACITY], MAX_SENDS_PER_TICK
    mov qword [rdi + ARK_OUTPUT_CONNECTS], connects
    mov qword [rdi + ARK_OUTPUT_CONNECT_CAPACITY], ARK_MAX_UPSTREAMS

    mov rdi, loop_message
    mov rsi, loop_message_length
    call platform_log

    sti                         ; Interrupts on: the timer can wake us.

    ; Each time round: give the app the time, call it, then sleep until the
    ; time it asked for (wake_at_ms). A sleeping CPU costs nothing, and
    ; under the Ark hypervisor the core goes to other guests meanwhile.
    ; One alarm reaches at most PIT_MAX_ALARM_MS ahead, so a long sleep is
    ; a few alarms in a row; the app isn't called in between.
    ;
    ; When events come in (the network card, later), its interrupt must
    ; wake this loop too, so the app sees them at once.
.update:
    call timer_now_ms           ; The time comes from the cycle counter.
    mov rdi, app_input
    mov [rdi + ARK_INPUT_NOW_MS], rax
    mov rdi, app_output         ; Start each time with nothing asked for,
    mov qword [rdi + ARK_OUTPUT_SEND_COUNT], 0      ; like the Linux platform.
    mov qword [rdi + ARK_OUTPUT_CONNECT_COUNT], 0
    mov qword [rdi + ARK_OUTPUT_WAKE_AT_MS], 0

    ; ark_app_update(&app_memory, &app_input, &app_output)
    mov rdi, app_memory
    mov rsi, app_input
    mov rdx, app_output
    call ark_app_update
    mov r12, [app_output + ARK_OUTPUT_WAKE_AT_MS] ; r12 = when to wake. Kept
                                                  ; across calls, like r13.

    ; How long to sleep: 0 means the next millisecond; a time already past
    ; means call the app again now.
.sleep:
    mov edi, 1
    test r12, r12
    jz .arm
    call timer_now_ms
    cmp rax, r12
    jae .update
    mov rdi, r12
    sub rdi, rax                ; ms to go. timer_arm cuts it to one alarm.
.arm:
    mov r13, [timer_ticks]      ; r13 = the alarm count before this alarm.
    call timer_arm

.wait:
    ; cli first, so the alarm can't go off between the check and hlt: then
    ; hlt would sleep through it. sti only takes effect after the next
    ; instruction, so "sti; hlt" can't miss it either.
    cli
    cmp [timer_ticks], r13
    jne .woken
    sti
    hlt                         ; Sleep until an interrupt: the alarm.
    jmp .wait
.woken:
    sti
    test r12, r12
    jnz .sleep                  ; Time yet? If not, sleep some more.
    jmp .update

halt_forever:
    cli                         ; No interrupts...
    hlt                         ; ...and stop the CPU.
    jmp halt_forever            ; If something wakes it anyway, stop again.

section .text

; --- Paging ---------------------------------------------------------------------

; paging_init(): map the first 2 MiB in 4 KiB pages instead of one 2 MiB
; page, and leave two pages out on purpose. Touching an address that isn't
; mapped is a page fault, so the bug stops right there, with a message,
; instead of silently overwriting memory:
;   - Page 0, so using a NULL pointer faults.
;   - The guard page right below the stack, so a stack overflow faults.
; It also makes the .text and .rodata pages read-only, so overwriting code
; or a constant faults too (a page fault whose error code has bit 1 set:
; "it was a write"). Same for the CPU's own tables: the page tables, GDT,
; IDT and TSS.
;
; And it marks every page except .text as "no execute" (NX). Then if a bug
; lets someone put machine code in memory, say in a request buffer, and
; jump to it, the CPU refuses to run it: a page fault whose error code has
; bit 4 set ("it was an instruction fetch").
;
; The rest of the first 1 GiB stays in boot.asm's 2 MiB pages. And it maps
; the device window (3-4 GiB), where devices like the network card have
; their registers.
paging_init:
    ; NX needs CPU support: cpuid 0x80000001 says so in edx bit 20. Every
    ; 64-bit CPU in use today has it. cpuid also writes rbx, which callers
    ; expect us to keep.
    push rbx
    mov eax, 0x80000001
    cpuid
    pop rbx
    test edx, 1 << 20
    jz .no_nx

    ; Turn NX on first: until then, PAGE_NO_EXECUTE in an entry is a
    ; reserved bit, and using that entry would fault.
    mov ecx, EFER
    rdmsr                       ; edx:eax = EFER
    or eax, EFER_NXE
    wrmsr

    ; Fill the table: entry i maps page i (address i * 4096) to itself.
    ; Everything starts writable and not executable; .text is changed below.
    mov rdi, low_page_table
    mov rax, PAGE_PRESENT | PAGE_WRITABLE | PAGE_NO_EXECUTE ; Entry 0.
    mov rcx, 512
.next_entry:
    mov [rdi], rax
    add rax, PAGE_SIZE
    add rdi, 8
    dec rcx
    jnz .next_entry

    ; Leave out page 0 and the guard page. An entry of 0 = "not present".
    mov qword [low_page_table], 0
    mov rax, stack_guard
    shr rax, 12                 ; Address -> page number (4096 = 2^12).
    mov qword [low_page_table + rax * 8], 0

    ; Make the code and the constants read-only, and let only the code run.
    ; program.ld starts and ends both sections on page boundaries, so these
    ; pages hold nothing else.
    mov rdi, program_text_start
    mov rsi, program_text_end
    mov rdx, PAGE_WRITABLE | PAGE_NO_EXECUTE
    call clear_page_bits
    mov rdi, program_rodata_start
    mov rsi, program_rodata_end
    mov rdx, PAGE_WRITABLE
    call clear_page_bits

    ; Make the CPU's own tables read-only too. With one bug that writes to
    ; memory, someone could otherwise rewrite them and undo every protection
    ; here, or send the next exception to code of their own:
    ;   - The GDT, IDT and TSS, filled in by exceptions_init and
    ;     timer_init, and the stack canary (all in the .ro_after_init
    ;     section).
    ;   - The page tables: boot.asm's three, low_page_table and
;     device_page_table.
    ; Nothing writes to them after this function. The new entries only take
    ; effect at the cr3 write below, so until then we can still change the PD.
    mov rdi, program_ro_after_init_start
    mov rsi, program_ro_after_init_end
    mov rdx, PAGE_WRITABLE
    call clear_page_bits
    mov rdi, BOOT_TABLES_START
    mov rsi, BOOT_TABLES_END
    mov rdx, PAGE_WRITABLE
    call clear_page_bits
    mov rdi, low_page_table
    lea rsi, [rdi + PAGE_SIZE]
    mov rdx, PAGE_WRITABLE
    call clear_page_bits
    mov rdi, device_page_table
    lea rsi, [rdi + PAGE_SIZE]
    mov rdx, PAGE_WRITABLE
    call clear_page_bits

    ; No code runs above 2 MiB (the app's memory and the rest), so mark
    ; boot.asm's other 2 MiB pages not executable too.
    mov rax, PAGE_NO_EXECUTE
    mov rcx, 1
.next_pd_entry:
    or [BOOT_PD_ADDRESS + rcx * 8], rax
    inc rcx
    cmp rcx, PD_ENTRIES
    jb .next_pd_entry

    ; Point the first 2 MiB entry at our table instead.
    mov rax, low_page_table
    or rax, PAGE_PRESENT | PAGE_WRITABLE
    mov [BOOT_PD_ADDRESS], rax

    ; The device window, 3-4 GiB, in 2 MiB pages, each mapped to itself.
    ; A device's registers aren't memory: reading one asks the device, and
    ; writing one tells it to do something. So the CPU must not keep copies
    ; in its cache, nor wait to write: the pages are "uncached". Never code.
    mov rdi, device_page_table
    mov rax, DEVICE_WINDOW_START | PAGE_PRESENT | PAGE_WRITABLE | PAGE_HUGE | PAGE_WRITE_THROUGH | PAGE_NO_CACHE | PAGE_NO_EXECUTE
    mov rcx, PD_ENTRIES
.next_device_entry:
    mov [rdi], rax
    add rax, LARGE_PAGE_SIZE
    add rdi, 8
    dec rcx
    jnz .next_device_entry
    mov rax, device_page_table
    or rax, PAGE_PRESENT | PAGE_WRITABLE
    mov [BOOT_PDPT_ADDRESS + DEVICE_WINDOW_PDPT_ENTRY * 8], rax

    ; The CPU caches page table entries. Writing cr3 empties that cache,
    ; so it reads our new entries.
    mov rax, cr3
    mov cr3, rax

    ; CR0.WP (write protect): without it Arkos ignores PAGE_WRITABLE
    ; and may write anywhere; only user programs would be stopped.
    mov rax, cr0
    or rax, 1 << 16
    mov cr0, rax
    ret

.no_nx:
    mov rdi, no_nx_message
    mov rsi, no_nx_message_length
    call platform_log
    jmp halt_forever

; clear_page_bits(rdi = start, rsi = end, rdx = bits): clear these bits in
; the low_page_table entry of every page from start up to (not including)
; end. Both must be on page boundaries and below 2 MiB.
clear_page_bits:
    shr rdi, 12                 ; Address -> page number (4096 = 2^12).
    shr rsi, 12                 ; One past the last page number.
    not rdx                     ; A mask that keeps every other bit.
.next_page:
    cmp rdi, rsi
    jae .done
    and [low_page_table + rdi * 8], rdx
    inc rdi
    jmp .next_page
.done:
    ret

; --- Stack canary ---------------------------------------------------------------

; The app is built with -fstack-protector-strong (see build_arkos.sh). A C
; function with an array on the stack then starts by copying
; __stack_chk_guard next to its return address (the "canary"), and checks
; the copy before it returns. A buffer that overflows toward the return
; address overwrites the canary first, so the check fails and the function
; calls __stack_chk_fail instead of returning to an address someone chose.
;
; This only works if the value can't be guessed, so it is random at each boot.

; stack_canary_init(): set __stack_chk_guard to a random value.
stack_canary_init:
    ; rdrand gives random numbers from the CPU. cpuid 1 says if it has it,
    ; in ecx bit 30. cpuid also writes rbx, which callers expect us to keep.
    push rbx
    mov eax, 1
    cpuid
    pop rbx
    test ecx, 1 << 30
    jz .no_rdrand

    ; rdrand sets the carry flag when it worked. It can fail for a moment
    ; when asked too often: Intel suggests trying 10 times.
    mov ecx, 10
.retry:
    rdrand rax
    jc .store
    dec ecx
    jnz .retry

.no_rdrand:
    ; No good random source: fall back to the CPU's cycle counter (rdtsc,
    ; edx:eax). It changes from boot to boot, but someone who knows the
    ; machine could guess it, so say so.
    rdtsc
    shl rdx, 32
    or rax, rdx
    push rax
    mov rdi, weak_canary_message
    mov rsi, weak_canary_message_length
    call platform_log
    pop rax

.store:
    ; Make the lowest byte 0, as Linux does. Bugs that copy C strings stop
    ; at a 0 byte, so they can't copy the canary out, or write it back.
    xor al, al
    mov [__stack_chk_guard], rax
    ret

; __stack_chk_fail(): called by the app's C code when a canary changed: a
; buffer on the stack overflowed. Returning would jump to an address that
; may have been overwritten, so stop instead.
global __stack_chk_fail
__stack_chk_fail:
    mov rdi, stack_smashed_message
    mov rsi, stack_smashed_message_length
    call platform_log
    jmp halt_forever

; --- App memory ---------------------------------------------------------------

; find_app_memory(rdi = bytes needed) -> rax: the start of that many bytes
; of free RAM, or 0 if no piece of the memory map is big enough.
;
; Only memory between LOW_MEMORY_END and MAPPED_MEMORY_END counts. Below
; 1 MiB is small and full of BIOS leftovers, Arkos and the page tables.
; Above 1 GiB isn't in the page tables yet: touching it would crash.
find_app_memory:
    movzx ecx, word [MEMORY_MAP_ADDRESS] ; rcx = entries left to look at.
    mov rsi, MEMORY_MAP_ENTRIES          ; rsi = the current entry.
.next_entry:
    test rcx, rcx
    jz .not_found
    cmp dword [rsi + E820_TYPE], E820_FREE
    jne .skip
    test dword [rsi + E820_EXTRA], 1     ; Bit 0 clear: ignore this entry.
    jz .skip

    mov rax, [rsi + E820_START]          ; rax = start
    mov rdx, rax
    add rdx, [rsi + E820_LENGTH]         ; rdx = end (one past the last byte)

    mov r8, LOW_MEMORY_END               ; start = max(start, 1 MiB)
    cmp rax, r8
    cmovb rax, r8
    add rax, PAGE_SIZE - 1               ; Round start up to a whole page.
    and rax, ~(PAGE_SIZE - 1)
    mov r8, MAPPED_MEMORY_END            ; end = min(end, 1 GiB)
    cmp rdx, r8
    cmova rdx, r8

    cmp rax, rdx                         ; Nothing left of this piece?
    jae .skip
    sub rdx, rax                         ; rdx = size of what's left
    cmp rdx, rdi
    jae .found                           ; Big enough: rax is the answer.
.skip:
    add rsi, E820_ENTRY_SIZE
    dec rcx
    jmp .next_entry
.not_found:
    xor eax, eax
.found:
    ret

section .rodata

hello_message: db "arkos: hello"
hello_message_length equ $ - hello_message

weak_canary_message: db "arkos: no rdrand, so the stack canary comes from the clock and could be guessed"
weak_canary_message_length equ $ - weak_canary_message

stack_smashed_message: db "arkos: stack buffer overflow detected (stack canary changed)"
stack_smashed_message_length equ $ - stack_smashed_message

no_nx_message: db "arkos: this CPU can't mark memory as not executable (NX)"
no_nx_message_length equ $ - no_nx_message

no_memory_message: db "arkos: not enough free memory for the app"
no_memory_message_length equ $ - no_memory_message

loop_message: db "arkos: calling the app, and sleeping in between"
loop_message_length equ $ - loop_message

; Written once at boot, then made read-only by paging_init, like the tables
; in exceptions.asm. Then a bug can't overwrite the canary with a value it
; knows.
section .ro_after_init progbits alloc noexec write align=8

global __stack_chk_guard
__stack_chk_guard: dq 0         ; Set by stack_canary_init.

section .bss nobits alloc noexec write align=4096

; Page tables must start on a 4 KiB boundary.
alignb PAGE_SIZE
low_page_table: resb PAGE_SIZE  ; 512 entries of 8 bytes: the first 2 MiB.
device_page_table: resb PAGE_SIZE ; 512 entries of 2 MiB: the device window.

; A page that paging_init leaves out of the page tables. It sits right
; below the stack, which grows down, so overflowing the stack faults here.
alignb PAGE_SIZE
stack_guard: resb PAGE_SIZE
stack: resb STACK_SIZE
stack_top:

alignb 8
app_memory: resb ARK_APP_MEMORY_SIZE
app_input:  resb ARK_INPUT_SIZE
app_output: resb ARK_OUTPUT_SIZE
sends:      resb MAX_SENDS_PER_TICK * ARK_SEND_SIZE
connects:   resb ARK_MAX_UPSTREAMS * ARK_CONNECT_SIZE
