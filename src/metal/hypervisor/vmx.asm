; VT-x: the CPU's support for running other machines ("guests").
;
; With VT-x on ("VMX operation"), the CPU can run guest code directly, at
; full speed, until the guest does something the hypervisor wants to see:
; an I/O port, hlt, cpuid, or an interrupt for the hypervisor. Then the CPU
; saves the guest's state, loads ours, and jumps to vm_exit: a "VM exit".
; We handle it, then go back in with vmresume: a "VM entry".
;
; Two structures do the work:
;   VMCS  One 4 KiB page per guest: its registers while it isn't running,
;         ours to load on each exit, and the controls: which events exit.
;   EPT   A second set of page tables per guest ("extended page tables").
;         The guest's own page tables turn its addresses into what it
;         thinks is physical memory; EPT turns that into real memory. Each
;         guest's EPT maps only its own pages, so it can't reach another
;         guest's memory, or ours: those addresses don't exist for it.
;
; Each guest starts as if boot.asm had just jumped to its kernel: in 64-bit
; mode at 0x10000, with the same page tables and memory map in its memory.
; So an unchanged Ark kernel runs as a guest.

[bits 64]

%include "hypervisor.inc"

extern platform_log             ; In serial.asm.
extern serial_write
extern serial_write_hex
extern serial_newline
extern host_stack_top           ; In hypervisor.asm.
extern handle_exit              ; In exits.asm.
extern alloc_page               ; In memory.asm.
extern alloc_large_page

global vmx_init
global guest_create
global enter_guest
global vmwrite_failed
global current_guest
global proc_controls

; Page table flags for the guest's own tables (same as boot.asm).
PAGE_PRESENT_WRITABLE equ 3
PAGE_HUGE             equ 1 << 7

; EPT entry bits: read, write, execute; for a 2 MiB page also its memory
; type (6 = write-back, normal memory) and "large page".
EPT_READ_WRITE_EXECUTE equ 7
EPT_WRITE_BACK         equ 6 << 3
EPT_LARGE_PAGE         equ 1 << 7
; The EPT pointer: the top table, write-back, and 4 levels (written as 3).
EPT_POINTER_FLAGS      equ 6 | (3 << 3)

; In the guest's memory map: free RAM, and "use this entry".
E820_FREE  equ 1
E820_VALID equ 1

; The guest's first CR0 and CR4: protected mode, paging, and PAE (as
; boot.asm leaves them), plus the bits VT-x requires (see guest_create).
GUEST_CR0_START equ (1 << 31) | (1 << 5) | (1 << 4) | (1 << 0) ; PG, NE, ET, PE
GUEST_CR4_START equ 1 << 5                                      ; PAE
GUEST_EFER_START equ (1 << 10) | (1 << 8)                       ; LMA, LME
CR4_VMXE        equ 1 << 13

; The guest's GDT: null, 64-bit code (0x08), data (0x10, unused but there
; for code that wants one), and a TSS (0x18, 16 bytes). Its kernel loads a
; GDT of its own soon after.
GUEST_CODE_SELECTOR equ 0x08
GUEST_DATA_SELECTOR equ 0x10
GUEST_TSS_SELECTOR  equ 0x18
GUEST_GDT_LIMIT     equ 5 * 8 - 1

; Access rights, as the VMCS wants them (the descriptor's type byte, then
; its flags 4 bits up). UNUSABLE marks a segment register as empty.
RIGHTS_CODE_64  equ 0xA09B      ; Present, code, accessed, 64-bit, 4 KiB units.
RIGHTS_TSS      equ 0x008B      ; Present, busy 64-bit TSS.
RIGHTS_UNUSABLE equ 1 << 16

section .text

; vmx_init() -> rax: 1 if VT-x is on and we can use it, 0 if not (it says
; why on the serial port).
vmx_init:
    push rbx

    ; --- Does the CPU have VT-x? cpuid 1: ecx bit 5. ---
    mov eax, 1
    cpuid
    test ecx, 1 << 5
    jz .no_vt_x

    ; --- Did the firmware leave it on? ---
    ; IA32_FEATURE_CONTROL: bit 0 locks the register until the next reset,
    ; bit 2 allows VT-x. If the firmware didn't lock it, we may set both.
    mov ecx, MSR_FEATURE_CONTROL
    rdmsr
    test eax, 1
    jnz .locked
    or eax, 1 | (1 << 2)
    wrmsr
    jmp .allowed
.locked:
    test eax, 1 << 2
    jz .off_in_firmware
.allowed:

    ; --- Which version of the VMCS, and which control MSRs ---
    ; IA32_VMX_BASIC: bits 0-30, the VMCS revision, which every VMCS must
    ; start with. Bit 55: the "true" control MSRs exist; they let us turn
    ; off some controls the old ones force on, like exiting on every
    ; mov to cr3.
    mov ecx, MSR_VMX_BASIC
    rdmsr
    and eax, 0x7FFFFFFF
    mov [vmcs_revision], eax
    test edx, 1 << (55 - 32)
    jz .old_msrs
    mov dword [pin_msr], MSR_VMX_TRUE_PINBASED
    mov dword [proc_msr], MSR_VMX_TRUE_PROCBASED
    mov dword [exit_msr], MSR_VMX_TRUE_EXIT
    mov dword [entry_msr], MSR_VMX_TRUE_ENTRY
    jmp .controls
.old_msrs:
    mov dword [pin_msr], MSR_VMX_PINBASED
    mov dword [proc_msr], MSR_VMX_PROCBASED
    mov dword [exit_msr], MSR_VMX_EXIT
    mov dword [entry_msr], MSR_VMX_ENTRY

    ; --- The controls: what makes a guest exit ---
.controls:
    ; A device interrupt (our timer) while a guest runs: exit, so the
    ; timer can take the CPU back from it.
    mov edi, [pin_msr]
    mov esi, PIN_EXTERNAL_INTERRUPT_EXITING
    call adjust_controls
    cmp rax, -1
    je .missing_feature
    mov [pin_controls], rax
    ; hlt: exit, so another guest can run. Every in and out: exit, so the
    ; guest can't reach real devices; we act out the few it uses.
    mov edi, [proc_msr]
    mov esi, PROC_HLT_EXITING | PROC_UNCONDITIONAL_IO_EXITING | PROC_SECONDARY_CONTROLS
    call adjust_controls
    cmp rax, -1
    je .missing_feature
    mov [proc_controls], rax
    mov edi, MSR_VMX_PROCBASED2
    mov esi, PROC2_ENABLE_EPT
    call adjust_controls
    cmp rax, -1
    je .missing_feature
    mov [proc2_controls], rax
    ; On exit: back to 64-bit mode, and swap EFER (the guest's NX bit and
    ; ours may differ).
    mov edi, [exit_msr]
    mov esi, EXIT_HOST_64_BIT | EXIT_SAVE_EFER | EXIT_LOAD_EFER
    call adjust_controls
    cmp rax, -1
    je .missing_feature
    mov [exit_controls], rax
    mov edi, [entry_msr]
    mov esi, ENTRY_GUEST_64_BIT | ENTRY_LOAD_EFER
    call adjust_controls
    cmp rax, -1
    je .missing_feature
    mov [entry_controls], rax

    ; EPT must support 4 levels, write-back memory and 2 MiB pages.
    mov ecx, MSR_VMX_EPT_VPID_CAP
    rdmsr
    and eax, (1 << 6) | (1 << 14) | (1 << 16)
    cmp eax, (1 << 6) | (1 << 14) | (1 << 16)
    jne .missing_feature

    ; --- CR0 and CR4 ---
    ; In VMX operation some bits must stay 1 (FIXED0) and some 0 (FIXED1
    ; says which may be 1). CR4.VMXE turns VMX operation on.
    mov ecx, MSR_VMX_CR0_FIXED0
    call read_msr
    mov [cr0_fixed0], rax
    mov ecx, MSR_VMX_CR0_FIXED1
    call read_msr
    mov [cr0_fixed1], rax
    mov ecx, MSR_VMX_CR4_FIXED0
    call read_msr
    mov [cr4_fixed0], rax
    mov ecx, MSR_VMX_CR4_FIXED1
    call read_msr
    mov [cr4_fixed1], rax
    mov rax, cr0
    or rax, [cr0_fixed0]
    and rax, [cr0_fixed1]
    mov cr0, rax
    mov rax, cr4
    or rax, CR4_VMXE
    or rax, [cr4_fixed0]
    and rax, [cr4_fixed1]
    mov cr4, rax

    ; --- vmxon ---
    ; Takes a 4 KiB page for the CPU's own use, starting with the revision.
    mov eax, [vmcs_revision]
    mov [vmxon_region], eax
    mov rax, vmxon_region
    push rax
    vmxon [rsp]                 ; Its operand: memory holding the address.
    pop rax
    jbe .vmxon_failed           ; Failure sets the carry or zero flag.

    mov rdi, ready_message
    mov rsi, ready_message_length
    call platform_log
    mov eax, 1
    pop rbx
    ret

.no_vt_x:
    mov rdi, no_vt_x_message
    mov rsi, no_vt_x_message_length
    jmp .fail
.off_in_firmware:
    mov rdi, off_in_firmware_message
    mov rsi, off_in_firmware_message_length
    jmp .fail
.missing_feature:
    mov rdi, missing_feature_message
    mov rsi, missing_feature_message_length
    jmp .fail
.vmxon_failed:
    mov rdi, vmxon_failed_message
    mov rsi, vmxon_failed_message_length
.fail:
    call platform_log
    xor eax, eax
    pop rbx
    ret

; adjust_controls(rdi = control MSR, rsi = the bits we want) -> rax: those
; bits plus any the CPU requires, or -1 if it can't give us one we want.
; The MSR's low half has the bits that must be 1, its high half those that
; may be 1.
adjust_controls:
    mov ecx, edi
    rdmsr
    mov r8d, esi
    or r8d, eax
    and r8d, edx
    mov eax, r8d                ; Zero-extends rax.
    and r8d, esi
    cmp r8d, esi
    jne .missing
    ret
.missing:
    mov rax, -1
    ret

; read_msr(ecx = MSR) -> rax: all 64 bits of it.
read_msr:
    rdmsr
    shl rdx, 32
    or rax, rdx
    ret

; guest_create(rdi = guest struct, rsi = kernel image, rdx = its length,
; rcx = its memory size (whole 2 MiB pages, at most GUEST_MEMORY_LIMIT),
; r8 = its number, 1 and up) -> rax: 1, or 0 if memory ran out. Prepares a
; guest to run, as if boot.asm had just started its kernel. Its struct must
; be zeros. The image must fit below GUEST_LOW_RAM_END (hypervisor.asm checks).
guest_create:
    push rbx
    push r12
    push r13
    push r14
    push r15
    push rbp
    mov rbx, rdi                ; rbx = the guest.
    mov r12, rsi                ; r12 = the image.
    mov r13, rdx                ; r13 = its length.
    mov [rbx + G_MEMORY_SIZE], rcx
    mov [rbx + G_NUMBER], r8

    ; --- Its VMCS and EPT tables: 4 KiB pages of zeros ---
    call alloc_page
    test rax, rax
    jz .no_memory
    mov [rbx + G_VMCS], rax
    call alloc_page             ; The EPT's top table (PML4)...
    test rax, rax
    jz .no_memory
    mov r15, rax                ; r15 = its EPT.
    mov [rbx + G_EPT], rax
    call alloc_page             ; ...its level 3 table (PDPT)...
    test rax, rax
    jz .no_memory
    or rax, EPT_READ_WRITE_EXECUTE
    mov [r15], rax              ; PML4[0] -> PDPT
    and rax, ~0xFFF
    mov r14, rax                ; r14 = the PDPT, for a moment.
    call alloc_page             ; ...and its level 2 table (PD): 512
    test rax, rax               ; entries of 2 MiB, 1 GiB in all.
    jz .no_memory
    mov rbp, rax                ; rbp = the next PD entry.
    or rax, EPT_READ_WRITE_EXECUTE
    mov [r14], rax              ; PDPT[0] -> PD

    ; --- Its memory: 2 MiB pages of zeros, one PD entry each ---
    ; Guest-physical 0 to its memory size, and nothing else: any other
    ; address has no entry, so reaching for it stops the guest. Zeros, so
    ; nothing left in that RAM, like another guest's data, reaches it.
    mov r14, [rbx + G_MEMORY_SIZE]
    shr r14, 21                 ; r14 = pages left to give it.
.next_page:
    call alloc_large_page
    test rax, rax
    jz .no_memory
    cmp qword [rbx + G_MEMORY], 0
    jne .zero_page
    mov [rbx + G_MEMORY], rax   ; The first page: guest-physical 0.
.zero_page:
    mov rdx, rax
    mov rdi, rax
    mov ecx, LARGE_PAGE / 8
    xor eax, eax
    cld
    rep stosq
    or rdx, EPT_READ_WRITE_EXECUTE | EPT_WRITE_BACK | EPT_LARGE_PAGE
    mov [rbp], rdx
    add rbp, 8
    dec r14
    jnz .next_page

    ; --- The kernel, where boot.asm would have loaded it ---
    mov r14, [rbx + G_MEMORY]   ; r14 = its first page, guest-physical 0.
    cmp r13, GUEST_KERNEL_LIMIT
    ja .no_memory
    lea rdi, [r14 + GUEST_KERNEL]
    mov rsi, r12
    mov rcx, r13
    rep movsb

    ; --- What boot.asm would have left ---
    ; The GDT.
    lea rdi, [r14 + GUEST_GDT]
    mov qword [rdi], 0
    mov rax, 0x00AF9B000000FFFF ; 64-bit code, like RIGHTS_CODE_64.
    mov [rdi + GUEST_CODE_SELECTOR], rax
    mov rax, 0x00CF93000000FFFF ; Data, like RIGHTS_DATA.
    mov [rdi + GUEST_DATA_SELECTOR], rax
    mov rax, 0x00008B0000000067 ; A TSS at 0, 104 bytes, like RIGHTS_TSS.
    mov [rdi + GUEST_TSS_SELECTOR], rax
    mov qword [rdi + GUEST_TSS_SELECTOR + 8], 0

    ; Page tables mapping its first 1 GiB to itself, in 2 MiB pages.
    mov qword [r14 + GUEST_PML4], GUEST_PDPT | PAGE_PRESENT_WRITABLE
    mov qword [r14 + GUEST_PDPT], GUEST_PD | PAGE_PRESENT_WRITABLE
    lea rdi, [r14 + GUEST_PD]
    mov eax, PAGE_PRESENT_WRITABLE | PAGE_HUGE
    mov ecx, 512
.next_guest_page:
    mov [rdi], rax
    add rax, LARGE_PAGE
    add rdi, 8
    dec ecx
    jnz .next_guest_page

    ; The memory map, as the BIOS's E820 would give it: free below the old
    ; BIOS area, and from 1 MiB to the end of its memory. Entries are
    ; start (8 bytes), length (8), type (4), flags (4).
    lea rdi, [r14 + GUEST_MEMORY_MAP]
    mov word [rdi], 2
    mov qword [rdi + 8], 0
    mov qword [rdi + 16], GUEST_LOW_RAM_END
    mov dword [rdi + 24], E820_FREE
    mov dword [rdi + 28], E820_VALID
    mov qword [rdi + 32], GUEST_HIGH_RAM
    mov rax, [rbx + G_MEMORY_SIZE]
    sub rax, GUEST_HIGH_RAM
    mov [rdi + 40], rax
    mov dword [rdi + 48], E820_FREE
    mov dword [rdi + 52], E820_VALID

    ; --- Its devices and FPU, as at power on ---
    mov byte [rbx + G_PIC_BASE], 8      ; The BIOS's timer vector.
    mov byte [rbx + G_PIC_MASK], 0xFF   ; boot.asm masks every line.
    mov qword [rbx + G_PIT2_DONE], -1   ; Channel 2 never started.
    mov word [rbx + G_FX], 0x037F       ; x87 control word after fninit.
    mov dword [rbx + G_FX + 24], 0x1F80 ; MXCSR: SSE exceptions masked.

    ; --- The VMCS ---
    ; vmclear: start it empty and "not launched". vmptrld: make it the one
    ; vmwrite and vmread work on.
    mov rax, [rbx + G_VMCS]
    mov ecx, [vmcs_revision]
    mov [rax], ecx
    push rax
    vmclear [rsp]
    jbe .vmcs_failed
    vmptrld [rsp]
    jbe .vmcs_failed
    pop rax

    ; Controls.
    VMWRITE PIN_CONTROLS, [pin_controls]
    VMWRITE PROC_CONTROLS, [proc_controls]
    VMWRITE PROC_CONTROLS2, [proc2_controls]
    VMWRITE EXIT_CONTROLS, [exit_controls]
    VMWRITE ENTRY_CONTROLS, [entry_controls]
    VMWRITE EXCEPTION_BITMAP, 0         ; The guest handles its own exceptions.
    VMWRITE PAGE_FAULT_MASK, 0
    VMWRITE PAGE_FAULT_MATCH, 0
    VMWRITE CR3_TARGET_COUNT, 0
    VMWRITE EXIT_MSR_STORE_COUNT, 0
    VMWRITE EXIT_MSR_LOAD_COUNT, 0
    VMWRITE ENTRY_MSR_LOAD_COUNT, 0
    VMWRITE ENTRY_INTERRUPTION, 0
    VMWRITE ENTRY_EXCEPTION_ERROR, 0
    VMWRITE ENTRY_INSTRUCTION_LENGTH, 0
    VMWRITE TPR_THRESHOLD, 0
    lea rax, [r15]
    or rax, EPT_POINTER_FLAGS
    VMWRITE EPT_POINTER, rax
    VMWRITE VMCS_LINK_POINTER, -1       ; No second VMCS.

    ; CR0 and CR4. The guest owns most bits. The ones VT-x needs fixed
    ; stay ours (the "mask"): when it reads one it sees the "shadow", and
    ; changing one makes it exit (exits.asm stops it). The one bit Ark sees
    ; differently is CR4.VMXE: on for real, off in its shadow.
    mov rax, GUEST_CR0_START
    or rax, [cr0_fixed0]
    and rax, [cr0_fixed1]
    VMWRITE GUEST_CR0, rax
    VMWRITE CR0_SHADOW, rax
    VMWRITE CR0_MASK, [cr0_fixed0]
    mov rax, GUEST_CR4_START
    or rax, [cr4_fixed0]
    and rax, [cr4_fixed1]
    VMWRITE GUEST_CR4, rax
    VMWRITE CR4_SHADOW, GUEST_CR4_START
    VMWRITE CR4_MASK, [cr4_fixed0]
    VMWRITE GUEST_CR3, GUEST_PML4
    VMWRITE GUEST_EFER, GUEST_EFER_START
    VMWRITE GUEST_DEBUGCTL, 0
    VMWRITE GUEST_DR7, 0x400            ; Its value at power on.

    ; Segments. The data segments are empty (selector 0), as boot.asm
    ; leaves them: 64-bit code doesn't use them, and Ark's kernel loads a
    ; GDT whose entry 0x10 is its TSS, so a stack segment of 0x10 would
    ; fault on its first iretq.
    VMWRITE GUEST_CS_SELECTOR, GUEST_CODE_SELECTOR
    VMWRITE GUEST_CS_BASE, 0
    VMWRITE GUEST_CS_LIMIT, 0xFFFFFFFF
    VMWRITE GUEST_CS_RIGHTS, RIGHTS_CODE_64
%assign i 0
%rep 5
%if i == 0
  %define SEGMENT ES
%elif i == 1
  %define SEGMENT SS
%elif i == 2
  %define SEGMENT DS
%elif i == 3
  %define SEGMENT FS
%else
  %define SEGMENT GS
%endif
    VMWRITE GUEST_%[SEGMENT]_SELECTOR, 0
    VMWRITE GUEST_%[SEGMENT]_BASE, 0
    VMWRITE GUEST_%[SEGMENT]_LIMIT, 0
    VMWRITE GUEST_%[SEGMENT]_RIGHTS, RIGHTS_UNUSABLE
%assign i i + 1
%endrep
    VMWRITE GUEST_TR_SELECTOR, GUEST_TSS_SELECTOR
    VMWRITE GUEST_TR_BASE, 0
    VMWRITE GUEST_TR_LIMIT, 0x67
    VMWRITE GUEST_TR_RIGHTS, RIGHTS_TSS
    VMWRITE GUEST_LDTR_SELECTOR, 0
    VMWRITE GUEST_LDTR_BASE, 0
    VMWRITE GUEST_LDTR_LIMIT, 0
    VMWRITE GUEST_LDTR_RIGHTS, RIGHTS_UNUSABLE
    VMWRITE GUEST_GDTR_BASE, GUEST_GDT
    VMWRITE GUEST_GDTR_LIMIT, GUEST_GDT_LIMIT
    VMWRITE GUEST_IDTR_BASE, 0          ; No IDT yet: interrupts stay off
    VMWRITE GUEST_IDTR_LIMIT, 0         ; until its kernel makes one.

    ; Where it starts, with interrupts off, like boot.asm's jump.
    VMWRITE GUEST_RIP, GUEST_KERNEL
    VMWRITE GUEST_RSP, GUEST_STACK
    VMWRITE GUEST_RFLAGS, 2             ; Bit 1 is always 1.
    VMWRITE GUEST_INTERRUPTIBILITY, 0
    VMWRITE GUEST_ACTIVITY, 0           ; Running (not halted).
    VMWRITE GUEST_PENDING_DEBUG, 0
    VMWRITE GUEST_SYSENTER_CS, 0
    VMWRITE GUEST_SYSENTER_ESP, 0
    VMWRITE GUEST_SYSENTER_EIP, 0

    ; --- Our state, loaded on every exit ---
    mov rax, cr0
    VMWRITE HOST_CR0, rax
    mov rax, cr3
    VMWRITE HOST_CR3, rax
    mov rax, cr4
    VMWRITE HOST_CR4, rax
    mov ecx, MSR_EFER
    call read_msr
    VMWRITE HOST_EFER, rax
    mov ax, cs
    movzx eax, ax
    VMWRITE HOST_CS_SELECTOR, rax
    VMWRITE HOST_SS_SELECTOR, 0         ; 64-bit mode needs no data segments.
    VMWRITE HOST_DS_SELECTOR, 0
    VMWRITE HOST_ES_SELECTOR, 0
    VMWRITE HOST_FS_SELECTOR, 0
    VMWRITE HOST_GS_SELECTOR, 0
    VMWRITE HOST_FS_BASE, 0
    VMWRITE HOST_GS_BASE, 0
    str ax                      ; Our TSS (exceptions.asm's).
    movzx eax, ax
    VMWRITE HOST_TR_SELECTOR, rax
    call tss_address
    VMWRITE HOST_TR_BASE, rax
    sub rsp, 16
    sgdt [rsp]                  ; 2 bytes of limit, then the address.
    mov rax, [rsp + 2]
    VMWRITE HOST_GDTR_BASE, rax
    sidt [rsp]
    mov rax, [rsp + 2]
    VMWRITE HOST_IDTR_BASE, rax
    add rsp, 16
    VMWRITE HOST_SYSENTER_CS, 0
    VMWRITE HOST_SYSENTER_ESP, 0
    VMWRITE HOST_SYSENTER_EIP, 0
    VMWRITE HOST_RSP, host_stack_top
    VMWRITE HOST_RIP, vm_exit

    mov byte [rbx + G_STATE], STATE_RUNNING
    mov eax, 1
    jmp .return
.vmcs_failed:
    pop rax
    mov rdi, vmcs_failed_message
    mov rsi, vmcs_failed_message_length
    call platform_log
    xor eax, eax
    jmp .return
.no_memory:
    xor eax, eax
.return:
    pop rbp
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; tss_address() -> rax: where our TSS is, read from its GDT entry, which
; splits the address into pieces (see exceptions.asm).
tss_address:
    sub rsp, 16
    sgdt [rsp]
    mov rsi, [rsp + 2]          ; rsi = the GDT.
    add rsp, 16
    str ax
    movzx eax, ax
    add rsi, rax                ; rsi = the TSS's entry.
    movzx eax, word [rsi + 2]   ; Address bits 0-15...
    movzx ecx, byte [rsi + 4]   ; ...16-23...
    shl ecx, 16
    or eax, ecx
    movzx ecx, byte [rsi + 7]   ; ...24-31...
    shl ecx, 24
    or eax, ecx
    mov ecx, [rsi + 8]          ; ...and 32-63.
    shl rcx, 32
    or rax, rcx
    ret

; enter_guest(rdi = guest): run it, from where it last stopped. Its VMCS
; must be the current one (scheduler.asm). Never returns: the next exit
; comes in at vm_exit.
enter_guest:
    mov rax, rdi
    mov [current_guest], rax
    ; The first entry is vmlaunch, the rest vmresume. Compare first: the
    ; movs below don't change the flags.
    cmp byte [rax + G_LAUNCHED], 0
    mov byte [rax + G_LAUNCHED], 1
    mov rcx, [rax + G_REGISTERS + REG_RCX * 8]
    mov rdx, [rax + G_REGISTERS + REG_RDX * 8]
    mov rbx, [rax + G_REGISTERS + REG_RBX * 8]
    mov rbp, [rax + G_REGISTERS + REG_RBP * 8]
    mov rsi, [rax + G_REGISTERS + REG_RSI * 8]
    mov rdi, [rax + G_REGISTERS + REG_RDI * 8]
    mov r8,  [rax + G_REGISTERS + 8 * 8]
    mov r9,  [rax + G_REGISTERS + 9 * 8]
    mov r10, [rax + G_REGISTERS + 10 * 8]
    mov r11, [rax + G_REGISTERS + 11 * 8]
    mov r12, [rax + G_REGISTERS + 12 * 8]
    mov r13, [rax + G_REGISTERS + 13 * 8]
    mov r14, [rax + G_REGISTERS + 14 * 8]
    mov r15, [rax + G_REGISTERS + 15 * 8]
    mov rax, [rax + G_REGISTERS + REG_RAX * 8]
    jne .resume
    vmlaunch
    jmp entry_refused
.resume:
    vmresume
    jmp entry_refused

; Where every exit lands, on host_stack_top. The CPU saved the guest's rsp,
; rip and rflags in the VMCS, but not the others: save them in its struct.
vm_exit:
    push rax
    mov rax, [current_guest]
    mov [rax + G_REGISTERS + REG_RCX * 8], rcx
    mov [rax + G_REGISTERS + REG_RDX * 8], rdx
    mov [rax + G_REGISTERS + REG_RBX * 8], rbx
    mov [rax + G_REGISTERS + REG_RBP * 8], rbp
    mov [rax + G_REGISTERS + REG_RSI * 8], rsi
    mov [rax + G_REGISTERS + REG_RDI * 8], rdi
    mov [rax + G_REGISTERS + 8 * 8], r8
    mov [rax + G_REGISTERS + 9 * 8], r9
    mov [rax + G_REGISTERS + 10 * 8], r10
    mov [rax + G_REGISTERS + 11 * 8], r11
    mov [rax + G_REGISTERS + 12 * 8], r12
    mov [rax + G_REGISTERS + 13 * 8], r13
    mov [rax + G_REGISTERS + 14 * 8], r14
    mov [rax + G_REGISTERS + 15 * 8], r15
    pop rcx
    mov [rax + G_REGISTERS + REG_RAX * 8], rcx
    jmp handle_exit

; vmlaunch or vmresume refused to even try: the VMCS itself is wrong, which
; is our bug, not the guest's. Say why and stop.
entry_refused:
    mov rsp, host_stack_top
    mov rdi, entry_refused_message
    mov rsi, entry_refused_message_length
    call serial_write
    VMREAD rdi, INSTRUCTION_ERROR       ; Intel's list: SDM volume 3, 31.4.
    call serial_write_hex
    call serial_newline
    jmp halt

; A VMWRITE refused a field: also our bug. r10 = the field.
vmwrite_failed:
    mov rsp, host_stack_top
    push r10
    push r10
    mov rdi, vmwrite_failed_message
    mov rsi, vmwrite_failed_message_length
    call serial_write
    pop rdi
    pop rdi
    call serial_write_hex
    call serial_newline
halt:
    cli
    hlt
    jmp halt

section .rodata

ready_message: db "hypervisor: VT-x is on"
ready_message_length equ $ - ready_message
no_vt_x_message: db "hypervisor: this CPU has no VT-x (in VMware: turn on 'Virtualize Intel VT-x/EPT')"
no_vt_x_message_length equ $ - no_vt_x_message
off_in_firmware_message: db "hypervisor: the firmware turned VT-x off"
off_in_firmware_message_length equ $ - off_in_firmware_message
missing_feature_message: db "hypervisor: this CPU's VT-x lacks something we need (EPT, or an exit control)"
missing_feature_message_length equ $ - missing_feature_message
vmxon_failed_message: db "hypervisor: vmxon failed"
vmxon_failed_message_length equ $ - vmxon_failed_message
vmcs_failed_message: db "hypervisor: vmclear or vmptrld failed"
vmcs_failed_message_length equ $ - vmcs_failed_message
entry_refused_message: db "hypervisor: VM entry refused, error "
entry_refused_message_length equ $ - entry_refused_message
vmwrite_failed_message: db "hypervisor: vmwrite refused field "
vmwrite_failed_message_length equ $ - vmwrite_failed_message

section .bss

alignb 4096
vmxon_region: resb 4096

alignb 8
current_guest:  resq 1          ; The guest running now, or last.
vmcs_revision:  resd 1
pin_msr:        resd 1          ; Which MSRs say what controls we may use.
proc_msr:       resd 1
exit_msr:       resd 1
entry_msr:      resd 1
pin_controls:   resq 1          ; The controls every guest gets.
proc_controls:  resq 1
proc2_controls: resq 1
exit_controls:  resq 1
entry_controls: resq 1
cr0_fixed0:     resq 1
cr0_fixed1:     resq 1
cr4_fixed0:     resq 1
cr4_fixed1:     resq 1
