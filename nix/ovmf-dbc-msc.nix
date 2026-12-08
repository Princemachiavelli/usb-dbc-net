# OVMF whose UsbMassStorageDxe takes a DbC disk (dbc_msc) as USB mass
# storage: the edk2 patch in nix/, on nixpkgs' OVMF. Use its fd output.
{ OVMF }:
OVMF.overrideAttrs (old: {
  pname = "OVMF-dbc-msc";
  patches = (old.patches or [ ]) ++ [ ./edk2-dbc-msc.patch ];
})
