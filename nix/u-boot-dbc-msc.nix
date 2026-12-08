# U-Boot for QEMU's arm64 virt machine, with xHCI and USB storage, and the
# patch that lets usb_storage take a DbC disk (dbc_msc). Without patched, the
# same build with only the configuration, to show stock U-Boot passes the
# disk by. vm-dbc-msc runs it under TCG, so it is cross-built from x86_64.
#
# It boots unattended: it lists what it finds on USB, boots the first
# bootflow, and powers off if nothing booted.
{
  lib,
  pkgsCross,
  patched ? true,
}:
pkgsCross.aarch64-multiplatform.buildUBoot {
  defconfig = "qemu_arm64_defconfig";
  extraPatches = lib.optional patched ./u-boot-dbc-msc.patch;
  extraConfig = ''
    CONFIG_USB_XHCI_HCD=y
    CONFIG_USB_XHCI_PCI=y
    CONFIG_USB_STORAGE=y
    CONFIG_CMD_USB=y
    CONFIG_BOOTDELAY=0
    CONFIG_BOOTCOMMAND="usb start; usb tree; usb storage; bootflow scan -l; bootflow scan -b; echo DBC-MSC: nothing booted; poweroff"
  '';
  filesToInstall = [
    "u-boot.bin"
    ".config"
  ];
  extraMeta.platforms = [ "aarch64-linux" ];
}
