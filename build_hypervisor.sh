#!/usr/bin/env bash
# Usage: ./build_hypervisor.sh         build the hypervisor's disk image,
#                                      debug/hypervisor/ark-hypervisor.img
#        ./build_hypervisor.sh run     build it, then boot it in QEMU. QEMU on
#                                      macOS has no VT-x to give it, so it
#                                      only gets as far as saying so.
#        ./build_hypervisor.sh vmware  build it, then make a VMware Fusion
#                                      machine for it, with VT-x turned on
#                                      inside ("nested virtualisation"):
#                                      debug/hypervisor/ark-hypervisor.vmwarevm
#        ./build_hypervisor.sh vmware debug
#                                      the same, then start it without a
#                                      window, waiting for GDB on port 8864,
#                                      and show its serial port until it's
#                                      turned off.
#                                      Connect from VS Code ("Debug
#                                      hypervisor (VMware, macOS)").
#                                      Both use vmware_machine.sh.
#
# The guests are Arkos images, built first with build_arkos.sh, plus a small
# intruder and a spinner (src/metal/hypervisor/test/). See
# src/metal/hypervisor/guests.asm. Each image says how much memory and CPU
# it wants (ARK_APP_RESOURCES in its app).
#
# Runs on Linux and macOS, with the same tools as build_arkos.sh.
set -euo pipefail

cd "$(dirname "$0")"

if [[ "$(uname -s)" == "Darwin" ]]; then
    LD=x86_64-elf-ld
    OBJCOPY=x86_64-elf-objcopy
    NM=x86_64-elf-nm
    file_size() { stat -f %z "$1"; }
else
    LD=ld
    OBJCOPY=objcopy
    NM=nm
    file_size() { stat -c %s "$1"; }
fi

OUT="debug/hypervisor"
SRC="src/metal/hypervisor"
# What we share with Arkos: boot sector, serial port, exceptions, IDT,
# timer, linker script.
SHARED="src/metal/shared"
mkdir -p "$OUT"

DEBUG_FLAGS=()
if [[ "${1:-}" == "vmware" && "${2:-}" == "debug" ]]; then
    # Wait at the program's first line for the debugger (debugger.inc).
    DEBUG_FLAGS=(-D VMWARE_DEBUG)
fi

echo "Step 1: building the guests..."
# In a folder of our own, not debug/arkos/, so "Debug Arkos" can build
# there at the same time.
ARKOS="$OUT/arkos"
ARKOS_OUT="$ARKOS" ./build_arkos.sh test > /dev/null
cp "$ARKOS/arkos.bin" "$OUT/guest_test.bin"
ARKOS_OUT="$ARKOS" ./build_arkos.sh > /dev/null
cp "$ARKOS/arkos.bin" "$OUT/guest_real.bin"
nasm -f bin "$SRC/test/intruder.asm" -o "$OUT/intruder.bin"
nasm -f bin "$SRC/test/spinner.asm" -o "$OUT/spinner.bin"

echo "Step 2: assembling the hypervisor..."
OBJECTS=()
for source in "$SHARED"/*.asm; do
    [[ "$(basename "$source")" == "boot.asm" ]] && continue
    object="$OUT/shared_$(basename "${source%.asm}").o"
    nasm -f elf64 ${DEBUG_FLAGS[@]+"${DEBUG_FLAGS[@]}"} -g -F dwarf -I "$SHARED/" "$source" -o "$object"
    OBJECTS+=("$object")
done
# GUESTS=file picks another list of guests than $SRC/guests.asm, to try
# other mixes; the images it names must already be in $OUT.
GUESTS="${GUESTS:-$SRC/guests.asm}"
SOURCES=("$GUESTS")
for source in "$SRC"/*.asm; do
    [[ "$source" == "$SRC/guests.asm" ]] || SOURCES+=("$source")
done
for source in "${SOURCES[@]}"; do
    object="$OUT/$(basename "${source%.asm}").o"
    # -I "$OUT/": the guest list's incbin finds the guests' images there.
    # -I "$ARKOS/": platform.inc, which build_arkos.sh generated in step 1.
    nasm -f elf64 ${DEBUG_FLAGS[@]+"${DEBUG_FLAGS[@]}"} -g -F dwarf -I "$SRC/" -I "$OUT/" -I "$ARKOS/" -I "$SHARED/" -P debugger.inc "$source" -o "$object"
    OBJECTS+=("$object")
done

echo "Step 3: linking $OUT/hypervisor.elf..."
"$LD" -m elf_x86_64 -T "$SHARED/program.ld" -z noexecstack --build-id=none --no-warn-rwx-segments \
    "${OBJECTS[@]}" -o "$OUT/hypervisor.elf"
"$OBJCOPY" -O binary "$OUT/hypervisor.elf" "$OUT/hypervisor.bin"

# The same limits as Arkos: the boot sector loads at most 896 sectors at
# 0x10000, and everything, the BSS included, must end below 0x80000.
SECTORS=$(( ($(file_size "$OUT/hypervisor.bin") + 511) / 512 ))
if ((SECTORS > 896)); then
    echo "ERROR: the hypervisor is $SECTORS sectors, the boot sector loads at most 896"
    exit 1
fi
END=$("$NM" "$OUT/hypervisor.elf" | awk '$3 == "program_bss_end" { print $1 }')
if (( 16#$END > 0x80000 )); then
    echo "ERROR: the hypervisor ends at 0x$END, past 0x80000 where BIOS data starts"
    exit 1
fi

echo "Step 4: the boot sector and the disk image..."
nasm -f elf64 -g -F dwarf -D PROGRAM_SECTORS="$SECTORS" "$SHARED/boot.asm" -o "$OUT/boot.o"
"$LD" -m elf_x86_64 -Ttext=0x7C00 -e 0x7C00 -z noexecstack "$OUT/boot.o" -o "$OUT/boot.elf"
"$OBJCOPY" -O binary -j .text "$OUT/boot.elf" "$OUT/boot.bin"
cat "$OUT/boot.bin" "$OUT/hypervisor.bin" > "$OUT/ark-hypervisor.img"
echo "Built $OUT/ark-hypervisor.img (hypervisor: $SECTORS sectors)"

case "${1:-}" in
    run)
        exec qemu-system-x86_64 -nographic -m 1G -drive file="$OUT/ark-hypervisor.img",format=raw
        ;;
    bochs)
        # Bochs acts out a whole PC in software, VT-x and EPT included, so the
        # hypervisor runs on any Mac. It's slow, but its log says exactly
        # which check a failed VM entry broke (debug/hypervisor/bochs/bochs.log).
        B="$OUT/bochs"
        mkdir -p "$B"
        # Bochs wants a disk of whole cylinders: 2 of 16 heads x 63 sectors.
        cp "$OUT/ark-hypervisor.img" "$B/disk.img"
        truncate -s $((2 * 16 * 63 * 512)) "$B/disk.img"
        # A Bochs stopped with Ctrl-C leaves its lock on the disk behind.
        rm -f "$B/serial.log" "$B/disk.img.lock"
        # A Haswell: VT-x with EPT. clock: slowdown runs every clock from the
        # instructions Bochs carries out, never faster than real time. Then
        # the CPU's cycle counter and the timer chip agree, as on a real PC.
        # (With sync=realtime only the timer follows the real clock, and the
        # cycle counter runs far ahead whenever the machine sits in hlt.)
        # Seconds may be slower than real ones when Bochs can't keep up.
        cat > "$B/bochsrc" <<BOCHSRC
memory: guest=2048, host=2048
cpu: model=corei7_haswell_4770, count=1, ips=100000000
clock: sync=slowdown, time0=local
romimage: file=\$BXSHARE/BIOS-bochs-latest
vgaromimage: file=\$BXSHARE/VGABIOS-lgpl-latest.bin
display_library: nogui
ata0-master: type=disk, path="$B/disk.img", mode=flat, cylinders=2, heads=16, spt=63
boot: disk
com1: enabled=1, mode=file, dev=$B/serial.log
log: $B/bochs.log
BOCHSRC
        # Bochs starts in its debugger: "c" lets the machine run.
        echo c > "$B/debugger.rc"
        echo "Serial port: $B/serial.log (quit: Ctrl-C)"
        exec bochs -q -f "$B/bochsrc" -rc "$B/debugger.rc"
        ;;
    vmware)
        # 2 GiB: the guests' memory comes out of it.
        exec ./vmware_machine.sh "$OUT/ark-hypervisor.img" "$OUT/ark-hypervisor.vmwarevm" \
            "Ark hypervisor" 2048 ${2:+"$2"} 8864
        ;;
esac
