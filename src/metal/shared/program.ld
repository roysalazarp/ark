/*
 * Linker script: says where each part of the program goes in memory.
 * The boot sector loads the program at 0x10000 and jumps to its first byte,
 * so start (in .text.start) must come first.
 */

ENTRY(start)

SECTIONS
{
    . = 0x10000;

    /* .text and .rodata each get whole 4 KiB pages to themselves, so
     * main.asm can mark them read-only: page table permissions apply to
     * whole pages. */
    program_text_start = .;
    .text : {
        *(.text.start)
        *(.text .text.*)
    }
    . = ALIGN(4096);
    program_text_end = .;

    program_rodata_start = .;
    .rodata : { *(.rodata .rodata.*) }
    . = ALIGN(4096);
    program_rodata_end = .;

    /* Written once at boot, then made read-only too: the GDT, IDT and TSS,
     * and the stack canary. */
    program_ro_after_init_start = .;
    .ro_after_init : { *(.ro_after_init) }
    . = ALIGN(4096);
    program_ro_after_init_end = .;

    .data   : { *(.data .data.*) }

    .bss : {
        program_bss_start = .;
        *(.bss .bss.*)
        *(COMMON)
        program_bss_end = .;
    }

    /* Debug info and notes aren't loaded, so drop the parts we don't need. */
    /DISCARD/ : { *(.comment) *(.note .note.*) *(.eh_frame) }
}
