#!/usr/bin/env bash
# Usage: ./build_os.sh        build the Ark OS disk image into debug/arkos/,
#                             and the kernel's assembly into debug/arkos/asm/
#                             (kernel.s: from the compiler; kernel.lst: the
#                             linked kernel with addresses and C lines)
#        ./build_os.sh run    build it, then boot it in QEMU (quit: Ctrl-A then X)
#        ./build_os.sh debug  build it, then start QEMU paused, waiting for GDB
#                             on port 1234. Connect from VS Code ("Debug Ark OS")
#                             or from a terminal:
#                               gdb debug/arkos/kernel.elf -ex "target remote :1234"
#
# Put "asm" first to use the pure assembly kernel (src/platform/arkos/)
# instead of the C one (src/platform/arkos_c/):
#        ./build_os.sh asm
#        ./build_os.sh asm run
#        ./build_os.sh asm debug
#
# After "asm", put "test" to link the small test app (src/platform/arkos/
# test/app.c) instead of the real one (everything in src/ outside
# src/platform/). It checks the kernel on its own, without Ark's modules:
#        ./build_os.sh asm test run
#
# Runs on Linux and macOS. On macOS, install the cross tools first:
#   brew install qemu nasm x86_64-elf-gcc x86_64-elf-binutils x86_64-elf-gdb
set -euo pipefail

cd "$(dirname "$0")"

if [[ "$(uname -s)" == "Darwin" ]]; then
    # macOS's own compiler and linker can't make ELF files: use the cross tools.
    CC=x86_64-elf-gcc
    LD=x86_64-elf-ld
    AR=x86_64-elf-ar
    OBJCOPY=x86_64-elf-objcopy
    OBJDUMP=x86_64-elf-objdump
    NM=x86_64-elf-nm
    file_size() { stat -f %z "$1"; }
else
    CC=gcc
    LD=ld
    AR=ar
    OBJCOPY=objcopy
    OBJDUMP=objdump
    NM=nm
    file_size() { stat -c %s "$1"; }
fi

OUT="debug/arkos"
mkdir -p "$OUT"

# The two kernels are separate platforms, each with its own boot sector and
# linker script: src/platform/arkos/ (assembly) and src/platform/arkos_c/ (C).
KERNEL_LANGUAGE="c"
SRC="src/platform/arkos_c"
if [[ "${1:-}" == "asm" ]]; then
    KERNEL_LANGUAGE="asm"
    SRC="src/platform/arkos"
    shift
fi

APP="real"
if [[ "${1:-}" == "test" ]]; then
    if [[ "$KERNEL_LANGUAGE" != "asm" ]]; then
        echo "ERROR: the test app is only for the assembly kernel: ./build_os.sh asm test"
        exit 1
    fi
    APP="test"
    shift
fi

# Freestanding 64-bit kernel: no C library, no OS underneath.
#   -O0                  no optimizing, so a debugger steps line by line
#                        (like build.sh's debug build)
#   -mno-red-zone        interrupts will write below the stack pointer, so the
#                        compiler must not keep data there
#   -mgeneral-regs-only  no SSE/float registers: they are off until we enable them
#   -fno-pic, -static    fixed addresses, set by kernel.ld
#   -fno-tree-loop-distribute-patterns
#                        don't turn loops into memset/memcpy calls; our own
#                        memset is such a loop and would end up calling itself
KERNEL_CFLAGS=(-std=c89 -O0 -Iinclude
               -fno-tree-loop-distribute-patterns
               -ffreestanding -nostdinc -isystem "$($CC -print-file-name=include)"
               -fno-pic -fno-stack-protector -fno-asynchronous-unwind-tables
               -mno-red-zone -mgeneral-regs-only)
KERNEL_LDFLAGS=(-nostdlib -static -no-pie -Wl,--build-id=none
                # The kernel is loaded as one raw block that is writable and
                # runnable. True, but known: our own page tables will fix it.
                -Wl,--no-warn-rwx-segments
                -T "$SRC/kernel.ld")

if [[ "$KERNEL_LANGUAGE" == "asm" ]]; then
    echo "Checking platform.inc against platform.h..."
    # Each "NAME equ 8" line in platform.inc becomes "#define ASM_NAME 8",
    # and platform_check.c fails to compile if any of them is wrong.
    sed -n 's/^\([A-Z0-9_]*\)[[:space:]]*equ[[:space:]]*\([0-9]*\).*/#define ASM_\1 \2/p' \
        "$SRC/platform.inc" > "$OUT/platform_layout.h"
    "$CC" -std=c89 -Wall -Wextra -Wpedantic -Werror -Iinclude -I"$OUT" -fsyntax-only \
        -ffreestanding -nostdinc -isystem "$($CC -print-file-name=include)" \
        "$SRC/platform_check.c"

    echo "Step 1: building the $APP app into $OUT/app.a..."
    # The app is the program a customer writes. It knows nothing about the
    # kernel: it only talks to it through include/ark/platform.h. Its objects
    # are bundled into a static library, app.a, which step 3 links into the
    # kernel (there is no loader to open a .so file at boot).
    # Same freestanding rules as build.sh, plus what a kernel needs:
    #   -fno-pic             fixed addresses, set by kernel.ld
    #   -mno-red-zone        interrupts will write below the stack pointer
    #   -fstack-protector-strong
    #                        stack canaries: functions with arrays on the stack
    #                        check, before returning, that a random value next
    #                        to the return address is unchanged. If a buffer
    #                        overflowed, they call __stack_chk_fail instead.
    #   -mstack-protector-guard=global
    #                        read that value from __stack_chk_guard (both are
    #                        in kernel.asm), not from thread-local storage,
    #                        which Ark OS doesn't have
    APP_FLAGS=(-std=c89 -Wall -Wextra -Wpedantic -g -O0 -Iinclude
               -ffreestanding -nostdinc -isystem "$($CC -print-file-name=include)"
               -fno-pic -fno-asynchronous-unwind-tables
               -fstack-protector-strong -mstack-protector-guard=global
               -mno-red-zone)
    APP_SOURCES=()
    if [[ "$APP" == "test" ]]; then
        APP_SOURCES=("$SRC/test/app.c")
    else
        # (a while-read loop, not mapfile: macOS ships bash 3.2, which lacks it)
        while IFS= read -r source; do
            APP_SOURCES+=("$source")
        done < <(find src -path src/platform -prune -o -type f -name '*.c' -print | sort)
    fi
    APP_OBJECTS=()
    mkdir -p "$OUT/app"
    for source in "${APP_SOURCES[@]}"; do
        object="$OUT/app/$(basename "${source%.c}").o"
        "$CC" "${APP_FLAGS[@]}" -c "$source" -o "$object"
        APP_OBJECTS+=("$object")
    done
    # rcs: replace members, create the library if needed, and write an index
    # of its symbols so the linker can find them. Start fresh, so objects from
    # deleted sources don't linger in it.
    rm -f "$OUT/app.a"
    "$AR" rcs "$OUT/app.a" "${APP_OBJECTS[@]}"

    echo "Step 2: assembling the kernel..."
    # Every .asm file except the boot sector, which is built on its own below.
    KERNEL_OBJECTS=()
    for source in "$SRC"/*.asm; do
        [[ "$(basename "$source")" == "boot.asm" ]] && continue
        object="$OUT/$(basename "${source%.asm}").o"
        nasm -f elf64 -g -F dwarf -I "$SRC/" "$source" -o "$object"
        KERNEL_OBJECTS+=("$object")
    done

    echo "Step 3: linking the kernel and app.a into $OUT/kernel.elf..."
    # The kernel objects come before app.a: the linker only takes from a
    # library the objects that define something still missing, such as
    # ark_app_update, and whatever those need in turn.
    # The linker script places the kernel at 0x10000, where boot.asm jumps.
    # It puts kernel_start (in .text.start) first, whatever the file order.
    "$LD" -m elf_x86_64 -T "$SRC/kernel.ld" -z noexecstack --build-id=none --no-warn-rwx-segments \
        "${KERNEL_OBJECTS[@]}" "$OUT/app.a" -o "$OUT/kernel.elf"
else
    # The app is linked into the kernel: there is no file system to load
    # libark.so from, as the Linux platform does. Same sources as build.sh.
    # (a while-read loop, not mapfile: macOS ships bash 3.2, which lacks it)
    APP_SOURCES=()
    while IFS= read -r source; do
        APP_SOURCES+=("$source")
    done < <(find src -path src/platform -prune -o -type f -name '*.c' -print | sort)

    echo "Building kernel (C)..."
    "$CC" "${KERNEL_CFLAGS[@]}" -Wall -Wextra -Wpedantic -g "${KERNEL_LDFLAGS[@]}" \
        "$SRC/kernel.c" "${APP_SOURCES[@]}" -o "$OUT/kernel.elf"
    # Assembly for reading, like build.sh: same code flags, minus debug info
    # (which would bury the code), plus comments naming the variables.
    # Warnings were already shown above.
    mkdir -p "$OUT/asm"
    "$CC" "${KERNEL_CFLAGS[@]}" -S -fverbose-asm -w "$SRC/kernel.c" -o "$OUT/asm/kernel.s"
    # Assembly for debugging: the linked kernel taken apart, with the real
    # addresses GDB shows (0x10000 and up) and each C line above its code.
    "$OBJDUMP" -d -S -l --no-show-raw-insn "$OUT/kernel.elf" > "$OUT/asm/kernel.lst"
fi
# The boot sector can't read ELF files, so keep only the raw bytes.
"$OBJCOPY" -O binary "$OUT/kernel.elf" "$OUT/kernel.bin"

KERNEL_SECTORS=$(( ($(file_size "$OUT/kernel.bin") + 511) / 512 ))
# The kernel goes at 0x10000 and must stay below 0x80000 (BIOS data is above).
if ((KERNEL_SECTORS > 896)); then
    echo "ERROR: kernel is $KERNEL_SECTORS sectors, the boot sector loads at most 896"
    exit 1
fi
# The BSS (zeroed globals, like the stack) comes after the loaded bytes and
# isn't in kernel.bin, so check where it ends too.
KERNEL_END=$("$NM" "$OUT/kernel.elf" | awk '$3 == "kernel_bss_end" { print $1 }')
if (( 16#$KERNEL_END > 0x80000 )); then
    echo "ERROR: kernel ends at 0x$KERNEL_END, past 0x80000 where BIOS data starts"
    exit 1
fi

echo "Building boot sector..."
# Same idea as the kernel: build an ELF file with debug info (-g -F dwarf),
# so GDB can show boot.asm lines, then keep only the raw 512 bytes.
# The linker places it at 0x7C00, where the BIOS loads it.
nasm -f elf64 -g -F dwarf -D KERNEL_SECTORS="$KERNEL_SECTORS" "$SRC/boot.asm" -o "$OUT/boot.o"
"$LD" -m elf_x86_64 -Ttext=0x7C00 -e 0x7C00 -z noexecstack "$OUT/boot.o" -o "$OUT/boot.elf"
"$OBJCOPY" -O binary -j .text "$OUT/boot.elf" "$OUT/boot.bin"

if (($(file_size "$OUT/boot.bin") != 512)); then
    echo "ERROR: boot sector is $(file_size "$OUT/boot.bin") bytes, it must be exactly 512"
    exit 1
fi

# Disk image: boot sector, then the kernel, padded to whole sectors.
cat "$OUT/boot.bin" "$OUT/kernel.bin" > "$OUT/ark.img"
truncate -s $(( (1 + KERNEL_SECTORS) * 512 )) "$OUT/ark.img"

echo "Built $OUT/ark.img (kernel: $KERNEL_SECTORS sectors)"
if [[ "$KERNEL_LANGUAGE" == "c" ]]; then
    echo "Assembly written to $OUT/asm/kernel.s and $OUT/asm/kernel.lst"
fi

# -nographic: no window; the serial port prints to this terminal.
QEMU=(qemu-system-x86_64 -nographic -m 256M -drive file="$OUT/ark.img",format=raw)

case "${1:-}" in
    run)
        exec "${QEMU[@]}"
        ;;
    debug)
        # -s: listen for GDB on port 1234. -S: don't start the CPU until GDB says so.
        # VS Code waits for this exact line before it connects.
        echo "QEMU is waiting for the debugger on port 1234"
        exec "${QEMU[@]}" -s -S
        ;;
esac
