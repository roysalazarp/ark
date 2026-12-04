/*
 * Linker script: says where each part of the kernel goes in memory.
 * The boot sector loads the kernel at 0x10000 and jumps to its first byte,
 * so kernel_start (in .text.start) must come first.
 */

ENTRY(kernel_start)

SECTIONS
{
    . = 0x10000;

    /* .text and .rodata each get whole 4 KiB pages to themselves, so
     * kernel.asm can mark them read-only: page table permissions apply to
     * whole pages. */
    kernel_text_start = .;
    .text : {
        *(.text.start)
        *(.text .text.*)
    }
    . = ALIGN(4096);
    kernel_text_end = .;

    kernel_rodata_start = .;
    .rodata : { *(.rodata .rodata.*) }
    . = ALIGN(4096);
    kernel_rodata_end = .;

    .data   : { *(.data .data.*) }

    .bss : {
        kernel_bss_start = .;
        *(.bss .bss.*)
        *(COMMON)
        kernel_bss_end = .;
    }

    /* Debug info and notes aren't loaded, so drop the parts we don't need. */
    /DISCARD/ : { *(.comment) *(.note .note.*) *(.eh_frame) }
}
