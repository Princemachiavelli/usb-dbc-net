# The disk vm-dbc-msc presents through dbc_msc: 64 MiB, GPT, one EFI system
# partition. Each firmware finds its own way to boot it, and each says so:
# - UEFI: \EFI\BOOT\BOOTX64.EFI is the UEFI shell, which runs startup.nsh
#   from its own directory. That prints the boot option it was started as,
#   the boot options, and the mappings, then powers off.
# - U-Boot: bootstd's script bootmeth runs /boot.scr, which prints where it
#   was found and powers off.
# hello.txt is for reading back from each side.
{
  runCommand,
  dosfstools,
  edk2-uefi-shell,
  mtools,
  ubootTools,
  util-linux,
}:
runCommand "dbc-msc-disk.img"
  {
    nativeBuildInputs = [
      dosfstools
      mtools
      ubootTools
      util-linux
    ];
  }
  ''
    cat > startup.nsh <<'EOF'
    @echo -off
    echo "DBC-MSC: UEFI shell started from the DbC disk"
    dmpstore BootCurrent
    bcfg boot dump
    map -r
    type fs0:\hello.txt
    reset -s
    EOF
    cat > boot.cmd <<'EOF'
    echo DBC-MSC: U-Boot ran boot.scr from ''${devtype} ''${devnum}:''${distro_bootpart}
    poweroff
    EOF
    mkimage -A arm64 -O linux -T script -C none -d boot.cmd boot.scr
    echo "DBC-MSC hello" > hello.txt

    truncate -s 62M esp.img
    mkfs.vfat -n DBCMSC esp.img
    mmd -i esp.img ::/EFI ::/EFI/BOOT
    mcopy -i esp.img ${edk2-uefi-shell}/shell.efi ::/EFI/BOOT/BOOTX64.EFI
    mcopy -i esp.img startup.nsh ::/EFI/BOOT/startup.nsh
    mcopy -i esp.img boot.scr hello.txt ::/

    truncate -s 64M $out
    sfdisk $out <<'EOF'
    label: gpt
    start=1MiB, size=62MiB, type=C12A7328-F81F-11D2-BA4B-00A0C93EC93B, name="ESP"
    EOF
    dd if=esp.img of=$out bs=1M seek=1 conv=notrunc
  ''
