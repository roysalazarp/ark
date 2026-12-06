; WAIT_FOR_DEBUGGER: wait here until a debugger connects. Only in builds
; for debugging in VMware (assembled with -D VMWARE_DEBUG: build_arkos.sh
; and build_hypervisor.sh "vmware debug"); elsewhere it's nothing.
;
; VMware's debugger can only connect once the CPU is in 64-bit mode, and
; connecting earlier freezes the machine. So each program waits at its first
; line, which the boot sector reaches in 64-bit mode: it prints "waiting for
; the debugger" (vmware_machine.sh watches for it), then loops until the
; debugger sets debugger_attached (the VS Code configs do, once connected).
;
; The waiting itself is in debugger.asm. The build scripts include this
; file before each source with nasm's -P, so main.asm needs no %include
; line for it.

%macro WAIT_FOR_DEBUGGER 0
%ifdef VMWARE_DEBUG
    ; Only a call: labels here would become the owners of main.asm's
    ; .local labels, and the debugger would show them by the wrong names.
    extern wait_for_debugger
    call wait_for_debugger
%endif
%endmacro
