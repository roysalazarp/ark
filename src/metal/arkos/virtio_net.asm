; virtio-net: the network card of virtual machines. QEMU and Firecracker
; offer it, and so do clouds built on them. It isn't a copy of a real chip:
; virtio was designed for virtual machines, so it's simple to drive.
;
; This driver speaks virtio 1.0 and later ("modern") over PCI. It sends and
; receives whole Ethernet frames, nothing above that, and polls: the card
; never interrupts us.
;
; How it works. The card and the kernel share some of our memory:
;   - Buffers: where frames are. Ours: 16 to receive into, 16 to send from.
;   - Two queues ("virtqueues"): receive (0) and transmit (1). Each has:
;       descriptors  a table: "buffer i is at this address, this long"
;       available    a ring where we put descriptor numbers for the card
;       used         a ring where the card puts them back once it's done,
;                    with how many bytes it wrote
;     Each ring has an index that only goes up: the number of entries ever
;     written to it. Comparing it with how many we've looked at says if
;     there are new ones.
; To send, we fill a buffer, put its number in the transmit queue's
; available ring, and "notify" the card: a write to one of its registers.
; To receive, the card fills a buffer we gave it and puts it in the used
; ring. We copy the frame out and give the buffer back.
;
; The card also has registers of its own, in memory the BIOS chose (in its
; BARs). Its PCI "capabilities" list says where each part is:
;   common   setup: reset, features, the queues' addresses
;   notify   where to write to notify each queue
;   device   the card's own settings, like its MAC address
; Those addresses are in the device window kernel.asm maps (3-4 GiB).
;
; The virtio 1.2 spec, section 2 (queues), 3.1 (setting up) and 4.1 (PCI),
; and 5.1 (network card), has all the details.

[bits 64]

extern pci_find_device          ; In pci.asm.
extern pci_read32
extern pci_write32
extern pci_read_bar
extern platform_log             ; In serial.asm.

global virtio_net_init
global virtio_net_send
global virtio_net_receive
global virtio_net_mac

VIRTIO_VENDOR     equ 0x1AF4
VIRTIO_NET_DEVICE equ 0x1041    ; 0x1040 + 1: modern virtio, network card.

; Must match kernel.asm.
DEVICE_WINDOW_START equ 0xC0000000
DEVICE_WINDOW_END   equ 0x100000000

; --- PCI ---
PCI_COMMAND             equ 0x04 ; 2 bytes, then the status (2 bytes).
PCI_COMMAND_MEMORY      equ 1 << 1 ; Answer at the BARs' addresses.
PCI_COMMAND_BUS_MASTER  equ 1 << 2 ; May read and write our memory (DMA).
PCI_STATUS_CAPABILITIES equ 1 << (16 + 4) ; Has a capabilities list.
PCI_CAPABILITIES        equ 0x34 ; Where the list starts.

; One capability: a small entry in the PCI table.
CAP_ID         equ 0            ; Byte: 0x09 = "the vendor's own".
CAP_NEXT       equ 1            ; Byte: where the next one is, 0 = none.
CAP_TYPE       equ 3            ; Byte: which part of the card (virtio's own).
CAP_BAR        equ 4            ; Byte: which BAR it's in...
CAP_OFFSET     equ 8            ; ...and where in that BAR (4 bytes).
CAP_NOTIFY_MULTIPLIER equ 16    ; Notify only: see setup_queue.
CAP_ID_VENDOR  equ 0x09
CAP_TYPE_COMMON equ 1
CAP_TYPE_NOTIFY equ 2
CAP_TYPE_DEVICE equ 4

; --- Common registers ---
COMMON_DEVICE_FEATURE_SELECT equ 0x00 ; 4 bytes: which 32 features to read...
COMMON_DEVICE_FEATURE        equ 0x04 ; ...here: those the card offers.
COMMON_DRIVER_FEATURE_SELECT equ 0x08 ; Same, for those we take.
COMMON_DRIVER_FEATURE        equ 0x0C
COMMON_DEVICE_STATUS         equ 0x14 ; Byte: STATUS_ bits below.
COMMON_QUEUE_SELECT          equ 0x16 ; 2 bytes: which queue the next ones are about.
COMMON_QUEUE_SIZE            equ 0x18 ; 2 bytes: its largest size; we write ours.
COMMON_QUEUE_MSIX_VECTOR     equ 0x1A ; 2 bytes: which interrupt. We want none.
COMMON_QUEUE_ENABLE          equ 0x1C ; 2 bytes: 1 = start using it.
COMMON_QUEUE_NOTIFY_OFF      equ 0x1E ; 2 bytes: see setup_queue.
COMMON_QUEUE_DESCRIPTORS     equ 0x20 ; 8 bytes each: the addresses of
COMMON_QUEUE_AVAILABLE       equ 0x28 ; the queue's three parts.
COMMON_QUEUE_USED            equ 0x30

; Device status: we set them one after the other while setting up.
STATUS_ACKNOWLEDGE equ 1        ; "We've seen the card."
STATUS_DRIVER      equ 2        ; "We know how to drive it."
STATUS_DRIVER_OK   equ 4        ; "Set up: start."
STATUS_FEATURES_OK equ 8        ; "These are the features we take." The card
                                ; clears it again if it refuses them.
STATUS_FAILED      equ 128      ; "We gave up."

; Features: what the card can do, one bit each. We take only two.
FEATURE_MAC         equ 1 << 5  ; Feature 5: the card has a MAC address.
FEATURE_VERSION_1   equ 1 << 0  ; Feature 32 (bit 0 of the second 32):
                                ; virtio 1.0 or later.
NO_VECTOR           equ 0xFFFF

; --- Queues ---
RECEIVE_QUEUE  equ 0
TRANSMIT_QUEUE equ 1
QUEUE_SIZE     equ 16           ; Entries per queue. Must be a power of 2.

; A descriptor: 16 bytes.
DESCRIPTOR_SIZE    equ 16
DESCRIPTOR_ADDRESS equ 0        ; 8 bytes.
DESCRIPTOR_LENGTH  equ 8        ; 4 bytes.
DESCRIPTOR_FLAGS   equ 12       ; 2 bytes.
DESCRIPTOR_CARD_WRITES equ 2    ; Flag: the card writes this buffer (receive).

; The available ring: flags, index, then QUEUE_SIZE entries of 2 bytes.
AVAILABLE_FLAGS equ 0
AVAILABLE_INDEX equ 2
AVAILABLE_RING  equ 4
AVAILABLE_NO_INTERRUPT equ 1    ; Flag: don't interrupt us, we poll.

; The used ring: flags, index, then QUEUE_SIZE entries of 8 bytes.
USED_INDEX      equ 2
USED_RING       equ 4
USED_ENTRY_SIZE equ 8
USED_ID         equ 0           ; 4 bytes: the descriptor's number.
USED_LENGTH     equ 4           ; 4 bytes: how many bytes the card wrote.

; Where each part goes in a queue's memory. The card wants the descriptors
; on 16 bytes, the available ring on 2, and the used ring on 4.
QUEUE_DESCRIPTORS equ 0
QUEUE_AVAILABLE   equ QUEUE_SIZE * DESCRIPTOR_SIZE
QUEUE_USED        equ (QUEUE_AVAILABLE + 6 + 2 * QUEUE_SIZE + 3) & ~3
QUEUE_MEMORY_SIZE equ QUEUE_USED + 6 + USED_ENTRY_SIZE * QUEUE_SIZE

; --- Buffers ---
; Each frame comes after a 12-byte header (virtio_net_hdr) about checksums
; and splitting big packets. We ask for neither, so ours is all zeros, and
; we skip the card's.
NET_HEADER_SIZE equ 12
BUFFER_SIZE     equ 2048        ; Header + the largest frame (1514 bytes).
MAX_FRAME_SIZE  equ BUFFER_SIZE - NET_HEADER_SIZE

MAC_SIZE equ 6

section .text

; virtio_net_init() -> rax: 1 if the card is ready, 0 if there is none or
; it can't be set up (it says why on the serial port). Call after
; paging_init, which maps the device window.
virtio_net_init:
    push rbx
    push r12
    push r13
    push r14
    push r15

    mov rdi, VIRTIO_VENDOR
    mov rsi, VIRTIO_NET_DEVICE
    call pci_find_device
    cmp rax, -1
    je .not_found
    mov r12, rax                ; r12 = the card. Kept across calls.

    ; Let the card answer at its registers' addresses, and read and write
    ; our memory (the buffers and queues). Writing 0 to the status half
    ; changes nothing: its bits are cleared by writing 1.
    mov rdi, r12
    mov rsi, PCI_COMMAND
    call pci_read32
    mov r13d, eax               ; r13 = command and status.
    movzx edx, ax
    or edx, PCI_COMMAND_MEMORY | PCI_COMMAND_BUS_MASTER
    mov rdi, r12
    mov rsi, PCI_COMMAND
    call pci_write32

    ; --- Find the registers, through the capabilities list ---
    test r13d, PCI_STATUS_CAPABILITIES
    jz .no_registers
    mov rdi, r12
    mov rsi, PCI_CAPABILITIES
    call pci_read32
    movzx r13d, al              ; r13 = where the current capability is.
.next_capability:
    and r13d, 0xFC              ; Always on 4 bytes; 0 = the end.
    jz .capabilities_done
    mov rdi, r12
    mov esi, r13d
    call pci_read32
    mov r14d, eax               ; r14 = its id, next, length and type.
    cmp al, CAP_ID_VENDOR
    jne .skip_capability
    shr eax, CAP_TYPE * 8
    cmp al, CAP_TYPE_COMMON
    je .common
    cmp al, CAP_TYPE_NOTIFY
    je .notify
    cmp al, CAP_TYPE_DEVICE
    je .device
    jmp .skip_capability
    ; The spec says to use the first of each type, so later ones are skipped.
.common:
    cmp qword [common_registers], 0
    jne .skip_capability
    mov rdi, r12
    mov esi, r13d
    call capability_address
    mov [common_registers], rax
    jmp .skip_capability
.notify:
    cmp qword [notify_base], 0
    jne .skip_capability
    mov rdi, r12
    mov esi, r13d
    call capability_address
    mov [notify_base], rax
    mov rdi, r12
    lea esi, [r13d + CAP_NOTIFY_MULTIPLIER]
    call pci_read32
    mov [notify_multiplier], eax
    jmp .skip_capability
.device:
    cmp qword [device_registers], 0
    jne .skip_capability
    mov rdi, r12
    mov esi, r13d
    call capability_address
    mov [device_registers], rax
.skip_capability:
    mov eax, r14d
    shr eax, CAP_NEXT * 8
    movzx r13d, al
    jmp .next_capability
.capabilities_done:
    cmp qword [common_registers], 0
    je .no_registers
    cmp qword [notify_base], 0
    je .no_registers
    cmp qword [device_registers], 0
    je .no_registers

    ; --- Reset, then say hello ---
    mov rbx, [common_registers] ; rbx = the common registers.
    mov byte [rbx + COMMON_DEVICE_STATUS], 0
.wait_for_reset:                ; The card says 0 once it's reset.
    cmp byte [rbx + COMMON_DEVICE_STATUS], 0
    jne .wait_for_reset
    mov byte [rbx + COMMON_DEVICE_STATUS], STATUS_ACKNOWLEDGE
    mov byte [rbx + COMMON_DEVICE_STATUS], STATUS_ACKNOWLEDGE | STATUS_DRIVER

    ; --- Features ---
    mov dword [rbx + COMMON_DEVICE_FEATURE_SELECT], 1   ; Features 32-63.
    test dword [rbx + COMMON_DEVICE_FEATURE], FEATURE_VERSION_1
    jz .not_modern
    mov dword [rbx + COMMON_DEVICE_FEATURE_SELECT], 0   ; Features 0-31.
    test dword [rbx + COMMON_DEVICE_FEATURE], FEATURE_MAC
    jz .no_mac
    mov dword [rbx + COMMON_DRIVER_FEATURE_SELECT], 0
    mov dword [rbx + COMMON_DRIVER_FEATURE], FEATURE_MAC
    mov dword [rbx + COMMON_DRIVER_FEATURE_SELECT], 1
    mov dword [rbx + COMMON_DRIVER_FEATURE], FEATURE_VERSION_1
    mov byte [rbx + COMMON_DEVICE_STATUS], STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK
    test byte [rbx + COMMON_DEVICE_STATUS], STATUS_FEATURES_OK
    jz .features_refused

    ; --- Queues ---
    mov edi, RECEIVE_QUEUE
    mov rsi, receive_queue
    call setup_queue
    test rax, rax
    jz .no_queue
    mov [receive_notify], rax
    mov edi, TRANSMIT_QUEUE
    mov rsi, transmit_queue
    call setup_queue
    test rax, rax
    jz .no_queue
    mov [transmit_notify], rax

    ; Give the card every receive buffer: descriptor i is buffer i, always.
    xor ecx, ecx
.next_receive_buffer:
    imul rax, rcx, DESCRIPTOR_SIZE
    lea rdi, [receive_queue + QUEUE_DESCRIPTORS + rax]
    imul rax, rcx, BUFFER_SIZE
    add rax, receive_buffers
    mov [rdi + DESCRIPTOR_ADDRESS], rax
    mov dword [rdi + DESCRIPTOR_LENGTH], BUFFER_SIZE
    mov word [rdi + DESCRIPTOR_FLAGS], DESCRIPTOR_CARD_WRITES
    mov [receive_queue + QUEUE_AVAILABLE + AVAILABLE_RING + rcx * 2], cx
    inc ecx
    cmp ecx, QUEUE_SIZE
    jb .next_receive_buffer
    mov word [receive_queue + QUEUE_AVAILABLE + AVAILABLE_INDEX], QUEUE_SIZE
    mov word [receive_available], QUEUE_SIZE

    ; Every transmit buffer is free.
    xor ecx, ecx
.next_transmit_buffer:
    mov [transmit_free + rcx], cl
    inc ecx
    cmp ecx, QUEUE_SIZE
    jb .next_transmit_buffer
    mov word [transmit_free_count], QUEUE_SIZE

    ; --- Start ---
    mov byte [rbx + COMMON_DEVICE_STATUS], STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK | STATUS_DRIVER_OK
    mov rax, [receive_notify]   ; Only now may we notify: "buffers are here".
    mov word [rax], RECEIVE_QUEUE

    ; The MAC address, from the card's own registers, one byte at a time.
    mov rax, [device_registers]
    xor ecx, ecx
.next_mac_byte:
    mov dl, [rax + rcx]
    mov [virtio_net_mac + rcx], dl
    inc ecx
    cmp ecx, MAC_SIZE
    jb .next_mac_byte

    call log_ready
    mov eax, 1
    jmp .return

.not_found:
    mov rdi, not_found_message
    mov rsi, not_found_message_length
    jmp .log_and_fail
.no_registers:
    mov rdi, no_registers_message
    mov rsi, no_registers_message_length
    jmp .log_and_fail
.not_modern:
    mov rdi, not_modern_message
    mov rsi, not_modern_message_length
    jmp .give_up
.no_mac:
    mov rdi, no_mac_message
    mov rsi, no_mac_message_length
    jmp .give_up
.features_refused:
    mov rdi, features_refused_message
    mov rsi, features_refused_message_length
    jmp .give_up
.no_queue:
    mov rdi, no_queue_message
    mov rsi, no_queue_message_length
.give_up:
    ; Tell the card too, and forget the queues: send and receive then
    ; refuse, instead of writing to a card that isn't set up.
    mov byte [rbx + COMMON_DEVICE_STATUS], STATUS_FAILED
    mov qword [receive_notify], 0
    mov qword [transmit_notify], 0
.log_and_fail:
    call platform_log
    xor eax, eax
.return:
    pop r15
    pop r14
    pop r13
    pop r12
    pop rbx
    ret

; capability_address(rdi = card, rsi = where the capability is) -> rax: the
; address of the registers it describes, or 0 if they aren't in the device
; window, so we can't reach them.
capability_address:
    push rbx
    push r12
    push r13
    mov r12, rdi
    mov r13, rsi
    lea rsi, [r13 + CAP_BAR]
    call pci_read32
    movzx esi, al
    cmp esi, 5                  ; BARs are 0-5.
    ja .outside
    mov rdi, r12
    call pci_read_bar
    mov rbx, rax                ; rbx = where the BAR's registers start.
    mov rdi, r12
    lea rsi, [r13 + CAP_OFFSET]
    call pci_read32             ; rax = where in the BAR.
    add rax, rbx
    mov rcx, DEVICE_WINDOW_START
    cmp rax, rcx
    jb .outside
    mov rcx, DEVICE_WINDOW_END
    cmp rax, rcx
    jae .outside
    jmp .return
.outside:
    xor eax, eax
.return:
    pop r13
    pop r12
    pop rbx
    ret

; setup_queue(rdi = queue number, rsi = its memory) -> rax: where to write
; to notify the card about this queue, or 0 if the card has no such queue
; or only a smaller one.
setup_queue:
    mov rcx, [common_registers]
    mov [rcx + COMMON_QUEUE_SELECT], di
    movzx eax, word [rcx + COMMON_QUEUE_SIZE]
    cmp eax, QUEUE_SIZE         ; 0 means there is no such queue.
    jb .missing
    mov word [rcx + COMMON_QUEUE_SIZE], QUEUE_SIZE
    mov word [rcx + COMMON_QUEUE_MSIX_VECTOR], NO_VECTOR
    mov word [rsi + QUEUE_AVAILABLE + AVAILABLE_FLAGS], AVAILABLE_NO_INTERRUPT

    ; Each address is 8 bytes; the spec lets us write them 4 at a time.
    lea rax, [rsi + QUEUE_DESCRIPTORS]
    mov [rcx + COMMON_QUEUE_DESCRIPTORS], eax
    shr rax, 32
    mov [rcx + COMMON_QUEUE_DESCRIPTORS + 4], eax
    lea rax, [rsi + QUEUE_AVAILABLE]
    mov [rcx + COMMON_QUEUE_AVAILABLE], eax
    shr rax, 32
    mov [rcx + COMMON_QUEUE_AVAILABLE + 4], eax
    lea rax, [rsi + QUEUE_USED]
    mov [rcx + COMMON_QUEUE_USED], eax
    shr rax, 32
    mov [rcx + COMMON_QUEUE_USED + 4], eax

    ; Each queue's notify register is at
    ;   notify_base + the queue's notify_off * notify_multiplier
    movzx eax, word [rcx + COMMON_QUEUE_NOTIFY_OFF]
    imul eax, [notify_multiplier]
    add rax, [notify_base]
    mov word [rcx + COMMON_QUEUE_ENABLE], 1
    ret
.missing:
    xor eax, eax
    ret

; Prints "virtio-net: ready, MAC 52:54:00:12:34:56".
log_ready:
    sub rsp, 72                 ; Room for the line, and rsp stays on 16.
    lea rdi, [rsp]
    mov rsi, ready_message
    mov rcx, ready_message_length
    rep movsb                   ; rdi = right after the text.
    xor ecx, ecx
.next_byte:
    movzx eax, byte [virtio_net_mac + rcx]
    mov edx, eax
    shr eax, 4
    mov al, [hex_digits + rax]
    mov [rdi], al
    and edx, 0xF
    mov dl, [hex_digits + rdx]
    mov [rdi + 1], dl
    mov byte [rdi + 2], ':'
    add rdi, 3
    inc ecx
    cmp ecx, MAC_SIZE
    jb .next_byte
    lea rsi, [rdi - 1]          ; Without the last ':'.
    lea rdi, [rsp]
    sub rsi, rdi                ; The length.
    call platform_log
    add rsp, 72
    ret

; virtio_net_send(rdi = frame, rsi = length) -> rax: 1 if it's on its way,
; 0 if not: no card, all transmit buffers busy, or longer than
; MAX_FRAME_SIZE. The frame is an Ethernet frame (destination MAC first),
; without the checksum at the end, which the card adds. It's copied, so
; the caller may reuse its memory at once.
virtio_net_send:
    cmp qword [transmit_notify], 0
    je .refuse
    cmp rsi, MAX_FRAME_SIZE
    ja .refuse
    push rdi
    push rsi
    call take_back_sent
    pop rsi
    pop rdi
    movzx eax, word [transmit_free_count]
    test eax, eax
    jz .refuse
    dec eax
    mov [transmit_free_count], ax
    movzx edx, byte [transmit_free + rax] ; rdx = the buffer and descriptor.

    ; The header (all zeros), then the frame.
    imul r8, rdx, BUFFER_SIZE
    add r8, transmit_buffers    ; r8 = the buffer.
    mov qword [r8], 0
    mov dword [r8 + 8], 0
    mov r9, rsi                 ; r9 = the frame's length.
    mov rcx, rsi
    mov rsi, rdi
    lea rdi, [r8 + NET_HEADER_SIZE]
    rep movsb

    imul rax, rdx, DESCRIPTOR_SIZE
    lea rdi, [transmit_queue + QUEUE_DESCRIPTORS + rax]
    mov [rdi + DESCRIPTOR_ADDRESS], r8
    lea eax, [r9d + NET_HEADER_SIZE]
    mov [rdi + DESCRIPTOR_LENGTH], eax
    mov word [rdi + DESCRIPTOR_FLAGS], 0

    ; Into the available ring, then raise its index. x86 makes other
    ; observers, the card included, see our writes in the order we make
    ; them, so the card can't see the new index before the entry.
    movzx eax, word [transmit_available]
    mov ecx, eax
    and ecx, QUEUE_SIZE - 1
    mov [transmit_queue + QUEUE_AVAILABLE + AVAILABLE_RING + rcx * 2], dx
    inc eax
    mov [transmit_queue + QUEUE_AVAILABLE + AVAILABLE_INDEX], ax
    mov [transmit_available], ax
    mov rax, [transmit_notify]
    mov word [rax], TRANSMIT_QUEUE
    mov eax, 1
    ret
.refuse:
    xor eax, eax
    ret

; Puts the transmit buffers the card has finished sending back on the free
; list. Ignores numbers we never gave the card, so a confused card can't
; make us overrun the list.
take_back_sent:
    movzx ecx, word [transmit_used]
.next:
    cmp cx, [transmit_queue + QUEUE_USED + USED_INDEX]
    je .done
    mov eax, ecx
    and eax, QUEUE_SIZE - 1
    mov eax, [transmit_queue + QUEUE_USED + USED_RING + rax * USED_ENTRY_SIZE + USED_ID]
    cmp eax, QUEUE_SIZE
    jae .skip
    movzx edx, word [transmit_free_count]
    cmp edx, QUEUE_SIZE
    jae .skip
    mov [transmit_free + rdx], al
    inc edx
    mov [transmit_free_count], dx
.skip:
    inc ecx
    jmp .next
.done:
    mov [transmit_used], cx
    ret

; virtio_net_receive(rdi = buffer, rsi = its size) -> rax: the length of
; the next frame that arrived, now copied into the buffer, or 0 if none
; has (or there is no card). A frame longer than the buffer is cut short.
; The frame starts with the destination MAC; the card already checked and
; removed the checksum at the end.
virtio_net_receive:
    cmp qword [receive_notify], 0
    je .nothing
    movzx ecx, word [receive_used]
    cmp cx, [receive_queue + QUEUE_USED + USED_INDEX]
    je .nothing
    mov eax, ecx
    and eax, QUEUE_SIZE - 1
    lea r8, [receive_queue + QUEUE_USED + USED_RING + rax * USED_ENTRY_SIZE]
    mov r9d, [r8 + USED_ID]     ; r9 = which buffer.
    mov r10d, [r8 + USED_LENGTH] ; r10 = bytes the card wrote, header included.
    inc ecx
    mov [receive_used], cx
    cmp r9d, QUEUE_SIZE         ; Not a number we gave it: ignore.
    jae .nothing

    ; The frame's length: without the header, and never more than the
    ; buffers or the caller's buffer hold, whatever the card says.
    sub r10d, NET_HEADER_SIZE
    jae .length_positive
    xor r10d, r10d
.length_positive:
    mov eax, MAX_FRAME_SIZE
    cmp r10, rax
    cmova r10, rax
    cmp r10, rsi
    cmova r10, rsi

    imul rsi, r9, BUFFER_SIZE
    add rsi, receive_buffers + NET_HEADER_SIZE
    mov rcx, r10
    rep movsb                   ; rdi is already the caller's buffer.

    ; Give the buffer back to the card.
    movzx eax, word [receive_available]
    mov ecx, eax
    and ecx, QUEUE_SIZE - 1
    mov [receive_queue + QUEUE_AVAILABLE + AVAILABLE_RING + rcx * 2], r9w
    inc eax
    mov [receive_queue + QUEUE_AVAILABLE + AVAILABLE_INDEX], ax
    mov [receive_available], ax
    mov rax, [receive_notify]
    mov word [rax], RECEIVE_QUEUE
    mov rax, r10
    ret
.nothing:
    xor eax, eax
    ret

section .rodata

hex_digits: db "0123456789abcdef"

ready_message: db "virtio-net: ready, MAC "
ready_message_length equ $ - ready_message
not_found_message: db "virtio-net: no card found"
not_found_message_length equ $ - not_found_message
no_registers_message: db "virtio-net: can't find the card's registers in the device window"
no_registers_message_length equ $ - no_registers_message
not_modern_message: db "virtio-net: the card doesn't speak virtio 1.0 or later"
not_modern_message_length equ $ - not_modern_message
no_mac_message: db "virtio-net: the card has no MAC address"
no_mac_message_length equ $ - no_mac_message
features_refused_message: db "virtio-net: the card refused our features"
features_refused_message_length equ $ - features_refused_message
no_queue_message: db "virtio-net: the card's queues are missing or too small"
no_queue_message_length equ $ - no_queue_message

section .bss

; The queues and buffers: memory the card reads and writes itself.
alignb 16
receive_queue:  resb QUEUE_MEMORY_SIZE
alignb 16
transmit_queue: resb QUEUE_MEMORY_SIZE
alignb 16
receive_buffers:  resb QUEUE_SIZE * BUFFER_SIZE
transmit_buffers: resb QUEUE_SIZE * BUFFER_SIZE

alignb 8
common_registers: resq 1        ; The card's registers (see the top).
notify_base:     resq 1
device_registers: resq 1
receive_notify:  resq 1         ; Where to notify each queue. 0 = no card.
transmit_notify: resq 1
notify_multiplier: resd 1

; How many entries we've written to each available ring, and looked at in
; each used ring. They only go up, and wrap at 65536 like the rings' own.
receive_available:  resw 1
receive_used:       resw 1
transmit_available: resw 1
transmit_used:      resw 1

transmit_free_count: resw 1     ; How many transmit buffers are free...
transmit_free: resb QUEUE_SIZE  ; ...and their numbers.

virtio_net_mac: resb MAC_SIZE   ; This card's MAC address.
