{
  description = "IP networking between two hosts over USB, with no gadget mode on either side";

  inputs.nixpkgs.url = "https://channels.nixos.org/nixpkgs-unstable/nixexprs.tar.zst";

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;
      # raw_gadget, dummy_hcd, TUN and DbC are all Linux.
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems = f: lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      packages = forAllSystems (
        pkgs:
        rec {
          dbcnet = pkgs.callPackage ./nix/package.nix { };
          default = dbcnet;
          # For the default kernel; NixOS configurations build their own.
          xhci-hcd-dbc = pkgs.linuxPackages.callPackage ./nix/xhci-hcd-dbc.nix { };
          xhci-hcd-dbc-msc = pkgs.linuxPackages.callPackage ./nix/xhci-hcd-dbc.nix { msc = true; };
          dbcnet-kmod = pkgs.linuxPackages.callPackage ./nix/dbcnet-kmod.nix { };
          qemu-dbc = pkgs.callPackage ./nix/qemu-dbc.nix { };
        }
        # The firmware vm-dbc-msc boots from a dbc_msc disk: x86 OVMF, and
        # arm64 U-Boot cross-built.
        // lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
          ovmf-dbc-msc = pkgs.callPackage ./nix/ovmf-dbc-msc.nix { };
          u-boot-dbc-msc = pkgs.callPackage ./nix/u-boot-dbc-msc.nix { };
          u-boot-dbc-msc-unpatched = pkgs.callPackage ./nix/u-boot-dbc-msc.nix { patched = false; };
          dbc-msc-disk = pkgs.callPackage ./nix/dbc-msc-disk.nix { };
        }
      );

      checks = forAllSystems (
        pkgs:
        let
          packages = self.packages.${pkgs.stdenv.hostPlatform.system};
          inherit (packages) dbcnet qemu-dbc;
        in
        {
          # Builds and runs the framing unit tests.
          inherit dbcnet;
          vm-impostor = pkgs.callPackage ./nix/vm-impostor.nix { inherit dbcnet; };
          kconfig-split = pkgs.callPackage ./nix/kconfig-split.nix { };
          kconfig-split-msc = pkgs.callPackage ./nix/kconfig-split.nix { msc = true; };
          mainline = pkgs.callPackage ./nix/mainline.nix { };
          vm-dbc = pkgs.callPackage ./nix/vm-dbc.nix { inherit dbcnet qemu-dbc; };
          vm-dbc-notty = pkgs.callPackage ./nix/vm-dbc.nix {
            inherit dbcnet qemu-dbc;
            tty = false;
          };
          # upstream/'s series, as it would be sent, on mainline.
          vm-dbc-mainline = pkgs.callPackage ./nix/vm-dbc.nix {
            inherit dbcnet qemu-dbc;
            mainline = true;
          };
          vm-dbc-mainline-notty = pkgs.callPackage ./nix/vm-dbc.nix {
            inherit dbcnet qemu-dbc;
            tty = false;
            mainline = true;
          };
        }
        // lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "x86_64-linux") {
          # dbc_msc, read by Linux and booted by OVMF and U-Boot.
          vm-dbc-msc = pkgs.callPackage ./nix/vm-dbc-msc.nix {
            inherit (packages)
              dbc-msc-disk
              ovmf-dbc-msc
              qemu-dbc
              u-boot-dbc-msc
              u-boot-dbc-msc-unpatched
              ;
          };
        }
      );

      nixosModules = {
        target = ./nix/nixos-target.nix;
        debug-host = ./nix/nixos-debug-host.nix;
      };

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          inputsFrom = [ self.packages.${pkgs.stdenv.hostPlatform.system}.dbcnet ];
          packages = [ pkgs.clang-tools ];
        };
      });

      formatter = forAllSystems (pkgs: pkgs.nixfmt);
    };
}
