; PCI: the bus that connects the CPU to devices like the network card.
;
; Each device has a small table of 256 bytes, its "configuration space":
; who made it (vendor), what it is (device id), and where its own registers
; are (the BARs, "base address registers"). The CPU reads and writes that
; table through two I/O ports:
;   0xCF8  write which device and which 4 bytes of its table
;   0xCFC  then read or write those 4 bytes
;
; A device is found by its place on the bus: bus 0-255, slot 0-31, and
; function 0-7 (one card can hold several devices). Here that place is one
; number, like Linux's "BDF": bus << 8 | slot << 3 | function.
;
; The BIOS already gave every device's registers an address, so we only
; read the BARs, we don't choose them.

[bits 64]

global pci_read32
global pci_write32
global pci_find_device
global pci_read_bar

PCI_ADDRESS equ 0xCF8
PCI_DATA    equ 0xCFC
PCI_ENABLE  equ 1 << 31         ; In PCI_ADDRESS: "this is a configuration access".

PCI_VENDOR_ID  equ 0x00         ; 2 bytes, then the device id (2 bytes).
PCI_BAR0       equ 0x10         ; Six BARs of 4 bytes each.
PCI_NO_DEVICE  equ 0xFFFF       ; The vendor id read from an empty slot.
PCI_LAST_DEVICE equ 0xFFFF      ; Bus 255, slot 31, function 7.

BAR_IO       equ 1 << 0         ; Set: I/O ports, not memory.
BAR_TYPE     equ 3 << 1         ; Memory BARs: where the address may be...
BAR_TYPE_64  equ 2 << 1         ; ...anywhere in 64 bits: the next BAR holds the top half.
BAR_FLAGS    equ 0xF            ; The low 4 bits are flags, not address.

section .text

; pci_read32(rdi = device, rsi = offset) -> eax: 4 bytes of the device's
; table. offset is rounded down to a multiple of 4.
; Only changes rax, rcx and rdx, so callers can keep values in r8-r11.
pci_read32:
    call select
    mov dx, PCI_DATA
    in eax, dx
    ret

; pci_write32(rdi = device, rsi = offset, rdx = value). Same rules as above.
pci_write32:
    mov rcx, rdx                ; select uses dx for the port.
    push rcx
    call select
    pop rax
    mov dx, PCI_DATA
    out dx, eax
    ret

; Writes the device and offset to PCI_ADDRESS, as
;   bit 31  enable    bits 16-23  bus    bits 11-15  slot
;   bits 8-10  function    bits 2-7  which 4 bytes
; The device number already has bus, slot and function in that order, so
; it only moves up by 8.
select:
    mov eax, edi
    shl eax, 8
    mov ecx, esi
    and ecx, 0xFC
    or eax, ecx
    or eax, PCI_ENABLE
    mov dx, PCI_ADDRESS
    out dx, eax
    ret

; pci_find_device(rdi = vendor id, rsi = device id) -> rax: the first
; device with those ids, or -1 if there is none.
pci_find_device:
    mov r8, rsi
    shl r8, 16
    or r8, rdi                  ; r8 = what the first 4 bytes must be.
    xor r9d, r9d                ; r9 = the device we look at.
.next:
    mov rdi, r9
    mov rsi, PCI_VENDOR_ID
    call pci_read32
    cmp eax, r8d
    je .found
    ; An empty function 0 means an empty slot: skip its other 7 functions.
    cmp ax, PCI_NO_DEVICE
    jne .next_function
    test r9d, 7
    jnz .next_function
    add r9d, 8
    jmp .check_end
.next_function:
    inc r9d
.check_end:
    cmp r9d, PCI_LAST_DEVICE
    jbe .next
    mov rax, -1
    ret
.found:
    mov rax, r9
    ret

; pci_read_bar(rdi = device, rsi = BAR number, 0-5) -> rax: the address
; of that BAR's registers in memory, or 0 if it is I/O ports instead.
pci_read_bar:
    mov r8, rdi
    lea r9, [PCI_BAR0 + rsi * 4]
    mov rsi, r9
    call pci_read32
    test eax, BAR_IO
    jnz .io
    mov r10d, eax               ; r10 = the low half, with the flags.
    and eax, BAR_TYPE
    cmp eax, BAR_TYPE_64
    jne .32_bit
    mov rdi, r8
    lea rsi, [r9 + 4]
    call pci_read32             ; eax = the top half.
    shl rax, 32
    jmp .combine
.32_bit:
    xor eax, eax
.combine:
    and r10d, ~BAR_FLAGS
    or rax, r10
    ret
.io:
    xor eax, eax
    ret
