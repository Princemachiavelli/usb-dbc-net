# The target: its xHCI's Debug Capability becomes a network interface, dbc0,
# through dbc_net, or with msc.enable a USB disk through dbc_msc. Enable DbC with
# `echo enable > /sys/bus/pci/devices/<xHCI>/dbc`.
{ config, lib, ... }:
let
  cfg = config.hardware.dbc-net;
in
{
  options.hardware.dbc-net.tty = lib.mkEnableOption ''
    ttyDBC beside dbc_net. dbc_net stays the default; to switch a controller
    to the tty, write 0 to /sys/module/xhci_hcd/parameters/dbc_net and rebind
    the controller. Without this, the module has no tty code at all
  '';

  options.hardware.dbc-net.msc = {
    enable = lib.mkEnableOption ''
      dbc_msc beside dbc_net, and picks it: the DbC presents a disk image to the
      debug host as USB mass storage (1d6b:0013) instead of a network interface
    '';
    file = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/var/lib/dbc/disk.img";
      description = ''
        The file or block device to present. It is opened each time a debug
        host configures the device, and can also be set at run time through
        /sys/module/xhci_hcd/parameters/dbc_msc_file.
      '';
    };
    readOnly = lib.mkEnableOption "presenting the disk read-only";
  };

  options.hardware.dbc-net.patches = lib.mkOption {
    type = lib.types.nullOr (lib.types.listOf lib.types.path);
    default = null;
    description = ''
      The DbC series for xhci-hcd, if not the 6.18 one in nix/: for
      another kernel, such as mainline with nix/mainline-patches.nix.
    '';
  };

  config = {
    boot.extraModulePackages = [
      (config.boot.kernelPackages.callPackage ./xhci-hcd-dbc.nix (
        {
          inherit (cfg) tty;
          msc = cfg.msc.enable;
        }
        // lib.optionalAttrs (cfg.patches != null) { dbcPatches = cfg.patches; }
      ))
    ];
    assertions = [
      {
        assertion = cfg.msc.enable -> cfg.patches == null;
        message = "hardware.dbc-net.msc has a patch only for the 6.18 series in nix/";
      }
    ];
    boot.kernelParams =
      lib.optional (cfg.tty && !cfg.msc.enable) "xhci_hcd.dbc_net=1"
      ++ lib.optionals cfg.msc.enable (
        [ "xhci_hcd.dbc_msc=1" ]
        ++ lib.optional (cfg.msc.file != null) "xhci_hcd.dbc_msc_file=${cfg.msc.file}"
        ++ lib.optional cfg.msc.readOnly "xhci_hcd.dbc_msc_ro=1"
      );
  };
}
