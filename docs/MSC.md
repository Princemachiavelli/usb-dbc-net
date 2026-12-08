# dbc_msc: the DbC as a bootable USB disk

`dbc_msc` makes the target's xHCI Debug Capability present a disk image to
the debug host as USB mass storage. On the debug host, an OS or firmware
reads it, writes it, and boots from it.

It is a patch to `xhci-hcd` ([`nix/linux-dbc-msc.patch`](../nix/linux-dbc-msc.patch)),
applied after `dbc_net`'s. The debug host needs one small change to its
storage driver. The DbC's descriptors cannot claim the Mass Storage class,
so no debug host takes the disk without that change. The changes are:
- **Linux:** none to the code. `echo 1d6b 0013 > /sys/bus/usb/drivers/usb-storage/new_id`
  is enough.
- **edk2:** [`nix/edk2-dbc-msc.patch`](../nix/edk2-dbc-msc.patch), to
  `UsbMassStorageDxe`.
- **U-Boot:** [`nix/u-boot-dbc-msc.patch`](../nix/u-boot-dbc-msc.patch), to
  `common/usb_storage.c`.

Everything here is tested only against the QEMU emulation, in
`checks.x86_64-linux.vm-dbc-msc`.

## Why the debug host needs a change

What a DbC presents is fixed in silicon (xHCI §7.6):
- one configuration and one interface, with a bulk OUT and a bulk IN
  endpoint;
- interface class `0xdc` (Diagnostic) and subclass `0x02`;
- programmable fields: VID, PID, bcdDevice, the interface protocol byte,
  and the strings.

Storage drivers bind by interface class `0x08`. The edk2 driver checks the
class in `UsbMassDriverBindingSupported`. U-Boot checks it in
`usb_storage_probe` and in its DM match table, and Linux in `usb-storage`'s
table. So the class has to be overridden somewhere on the debug host:
- `dbc_msc` sets the protocol byte to `0x50`, Bulk-Only Transport, the one
  field it can set to a mass-storage value.
- Each debug-host change matches the DbC device by its ID: `1d6b:0013` with
  interface `dc/02/50`. Everything else is the stock BOT and SCSI code.
  - **edk2:** only `Supported()` needs the change. Its BOT transport is
    picked by the protocol byte, which already says Bulk-Only.
    - Its command set, though, still comes from the subclass, 0x02, not
      SCSI's 0x06. So `UsbBootDetectMedia` skips MODE SENSE, and edk2 never
      sees a read-only disk as write-protected: writes fail instead.
      Overriding the subclass in `UsbBotInit` too would fix that; it isn't
      done.
  - **U-Boot:** also sets the subclass it uses to SCSI.
- **Linux:** a dynamic ID (`new_id`) gives Bulk-Only with transparent SCSI
  by default. `usb-storage` logs that the entry "has an unneeded Protocol
  entry in unusual_devs.h". That message is aimed at static table entries
  and is harmless here.

`0x0013` is provisional, like `dbc_net`'s `0x0012`.

## The target: dbc_msc

### Choosing it

- `USB_XHCI_DBGCAP_MSC` is a new Kconfig option.
- With another function built, `xhci_hcd.dbc_msc=1` picks it ahead of
  `dbc_net` and ttyDBC, and like them it is read when a controller is set
  up.
- `USB_XHCI_DBGCAP` no longer depends on `TTY || NET`, since this function
  needs neither.
- [`nix/xhci-hcd-dbc.nix`](../nix/xhci-hcd-dbc.nix) builds it with
  `msc = true`, beside `dbc_net`.
- On NixOS:

  ```nix
  hardware.dbc-net.msc = {
    enable = true;
    file = "/var/lib/dbc-msc/disk.img";   # or a block device
    # readOnly = true;
  };
  ```

  This sets `xhci_hcd.dbc_msc=1` and `xhci_hcd.dbc_msc_file`. Only the 6.18
  series in `nix/` carries the patch, so the module asserts that
  `hardware.dbc-net.patches` is unset.

### The disk

- `dbc_msc_file` names a file or block device, and `dbc_msc_ro` makes it
  read-only.
  - Both are read each time a debug host configures the device, so the
    image can change between sessions.
  - At run time, both are writable in `/sys/module/xhci_hcd/parameters/`.
- A file that can't be opened read-write is opened read-only. MODE SENSE
  then reports write protection.
- Blocks are 512 bytes, and the size is rounded down to whole blocks.
- Without a file, the device still enumerates, as a drive with no medium
  (NOT READY, medium not present).

### The transport

- A kernel thread runs the Bulk-Only Transport, one transfer at a time:
  1. a CBW;
  2. the data phase;
  3. the CSW.
- It is a thread because file I/O sleeps, and DbC completions run with
  interrupts off.
- **Sessions:** each `configure` from the DbC core starts a new session.
  - A port reset, cable unplug or DbC disable flushes the requests, and
    the core calls `disconnect`. The thread then waits for the next
    `configure` and starts over at a CBW.
  - Every request is queued under a session check. So a request from an
    older session never reaches a newer session's rings.
- **Commands:**
  - INQUIRY;
  - REQUEST SENSE;
  - TEST UNIT READY;
  - READ CAPACITY (10, 16);
  - READ FORMAT CAPACITIES;
  - MODE SENSE (6, 10);
  - READ and WRITE (6, 10, 12, 16);
  - SYNCHRONIZE CACHE (10, 16);
  - VERIFY, START STOP UNIT, PREVENT ALLOW MEDIUM REMOVAL.

  Others fail with ILLEGAL REQUEST.
- **Buffers:** one 64 KiB buffer in each direction. Each is one TRB, since a
  naturally aligned 64 KiB buffer crosses no 64 KiB line, as in `dbc_net`.
  Each chunk but the last is a whole number of packets.

### What the DbC can't do, and what happens instead

- **No stall.** BOT uses stalls to cut short a data phase that does not
  match the host's length. In their place:
  - A data-in phase always sends exactly `dCBWDataTransferLength`. It is
    padded with zeroes, and the CSW's residue says how much was real.
  - A data-out phase is always taken in full, and what the command didn't
    use is dropped.

  BOT allows both. A failed command still moves its data, then reports
  failure in the CSW, with sense data for REQUEST SENSE.
- **No ZLP.** BOT doesn't need one. Both sides know every length in
  advance, so no transfer needs to end on a zero-length packet.
- **No class requests.** Software never sees endpoint 0, so there is no
  answer to Get Max LUN or Bulk-Only Mass Storage Reset.
  - The emulation stalls both. The xHCI spec may well require that of real
    DbC hardware too, but this repo has not checked.
  - All three debug hosts take a failed Get Max LUN as "one LUN".
  - Reset recovery after a failed Mass Storage Reset falls back to a port
    reset. That starts a new session here.
- **A bad CBW** (wrong length or signature) can't be stalled either. It is
  dropped, the host times out and resets the port, and a new session starts.

## The debug host's driver: in firmware

Firmware runs before any OS, so it can't share a VM with the target. In
`vm-dbc-msc`, each firmware runs in a nested QEMU (TCG) inside the test VM.
That QEMU takes the DbC device from the debug host's Linux by `usb-host`
passthrough, onto its own `qemu-xhci`.

The test disk ([`nix/dbc-msc-disk.nix`](../nix/dbc-msc-disk.nix)) is 64 MiB,
GPT, with one EFI system partition. It holds:
- `\EFI\BOOT\BOOTX64.EFI`, the UEFI shell. Beside it, a `startup.nsh`
  prints the boot option it was started as and powers off.
- `/boot.scr`, a U-Boot script that says where it was found and powers off.

### OVMF

[`nix/ovmf-dbc-msc.nix`](../nix/ovmf-dbc-msc.nix) is nixpkgs' OVMF with the
edk2 patch. The patched OVMF:
1. creates a boot option for the disk on its own;
2. boots it;
3. the shell runs `startup.nsh` from the disk.

From the test's console:

```
BdsDxe: starting Boot0002 "UEFI Linux Foundation Linux USB Debug Target 0001" from PciRoot(0x0)/Pci(0x1,0x0)/USB(0x0,0x0)
UEFI Interactive Shell v2.2
...
DBC-MSC: UEFI shell started from the DbC disk
Variable RT+BS 'EFIGlobalVariable:BootCurrent' DataSize = 0x02
  00000000: 02 00                                            *..*
...
Option: 02. Variable: Boot0002
  Desc    - UEFI Linux Foundation Linux USB Debug Target 0001
  DevPath - PciRoot(0x0)/Pci(0x1,0x0)/USB(0x0,0x0)
```

The test reads `BootCurrent` and checks that the option it names has a USB
device path. OVMF also carries an internal shell, which could have run the
same `startup.nsh` from the disk. Checking `BootCurrent` shows that the shell
was started as the USB disk's boot option, not the internal shell.

Stock OVMF, on the same device, prints `BdsDxe: No bootable option or device
was found.`

The boot option's name comes from the device's strings. `dbc_msc` leaves the
DbC core's defaults, "Linux Foundation" and "Linux USB Debug Target".

### U-Boot

[`nix/u-boot-dbc-msc.nix`](../nix/u-boot-dbc-msc.nix) is `qemu_arm64_defconfig`,
cross-built, with:
- xHCI, USB storage and `CMD_USB` turned on;
- a boot command that lists the bootflows, boots the first one, and
  powers off.

The patched U-Boot finds one storage device. bootstd's script bootmeth then
runs `/boot.scr` from `usb 0:1`. Stock U-Boot, with the same configuration,
finds 0 storage devices and boots nothing.

## Results

From the runs on 2026-12-07. The whole test takes about 35 s after boot:

| Debug host | Result |
|---|---|
| stock Linux | binds no driver |
| Linux `usb-storage` + `new_id` | 64 MiB read matches the image. A file written through the mounted ESP is in the image on the target. Sequential read: 624–699 MB/s over two runs. |
| OVMF + patch | boots the shell from the disk as `Boot0002`, a USB device path |
| stock OVMF | "No bootable option or device was found" |
| U-Boot + patch | 1 storage device; runs `boot.scr` from `usb 0:1` |
| stock U-Boot | 0 storage devices |

The read rate is from the emulation, which moves data with memcpy. It says
nothing about real hardware.

## Not done

- **Real hardware.** In particular, what real DbC does with class requests
  on endpoint 0 is unverified.
- **Other kernels.** The patch is for the 6.18 series in `nix/`; `upstream/`
  has no `dbc_msc` patch.
  - Its Kconfig side is checked in-tree by `checks.kconfig-split-msc`, with
    MSC alone (no tty) and with all three functions. It is booted only as
    the out-of-tree module.
- **edk2 and write protection.** See "Why the debug host needs a change".
- **Writes from firmware.** Only Linux writes in the test; the firmware
  only reads.
- **Upstreaming the debug-host changes.** For edk2 or U-Boot, an assigned
  product ID would come first.
- **Throughput work.** One transfer is in flight at a time, with no
  read-ahead. That is plenty for booting.
- **Strings.** The device keeps the DbC core's default strings.
