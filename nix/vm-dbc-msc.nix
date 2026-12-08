# dbc_msc, the DbC as a USB disk, seen by three debug hosts. One VM holds the
# target and the debug host, as in vm-dbc: the target's DbC presents a disk
# image (nix/dbc-msc-disk.nix) through dbc_msc, and the cable's device end
# enumerates on the second xHCI.
#
# - Linux: usb-storage, given the ID through new_id, reads and writes it.
# - OVMF and U-Boot: firmware has to run before an OS, so each runs in a
#   nested QEMU (TCG) in the VM, which takes the DbC device from the debug
#   host by usb-host passthrough. With the patches in nix/, each boots from
#   the disk; stock, neither sees a disk at all.
{
  testers,
  OVMF,
  dbc-msc-disk,
  ovmf-dbc-msc,
  qemu-dbc,
  u-boot-dbc-msc,
  u-boot-dbc-msc-unpatched,
}:
testers.runNixOSTest {
  name = "dbc-msc";

  nodes.machine =
    { lib, pkgs, ... }:
    {
      imports = [ ./nixos-target.nix ];
      hardware.dbc-net.msc = {
        enable = true;
        file = "/var/lib/dbc-msc/disk.img";
      };
      environment.systemPackages = [
        # The nested firmware VMs; qemu_test has only the host's target.
        pkgs.qemu
        pkgs.mtools
        pkgs.ripgrep
        pkgs.usbutils
      ];
      virtualisation.cores = 2;
      virtualisation.memorySize = 3072;
      # The test framework pins its own QEMU.
      virtualisation.qemu.package = lib.mkForce qemu-dbc;
      virtualisation.qemu.options = [
        "-device qemu-xhci,id=dbct,dbc=on"
        "-device qemu-xhci,id=dbch"
        "-device usb-dbc-peer,id=cable,dbc=dbct,bus=dbch.0"
      ];
    };

  testScript = ''
    import re

    DISK = "/var/lib/dbc-msc/disk.img"
    PASSTHROUGH = "-device qemu-xhci,id=xhci -device usb-host,bus=xhci.0,vendorid=0x1d6b,productid=0x0013"

    def wait(cmd, timeout=60):
        machine.wait_until_succeeds(cmd, timeout=timeout)

    def dbc(attr=""):
        return machine.succeed("dirname $(ls /sys/bus/pci/devices/*/dbc)").strip() + "/" + attr

    # The DbC device on the debug host, by its ID.
    def host_dev():
        return machine.succeed(
            "for d in /sys/bus/usb/devices/*; do"
            " [ \"$(cat $d/idVendor 2>/dev/null)\" = 1d6b ] &&"
            " [ \"$(cat $d/idProduct)\" = 0013 ] && basename $d; done; true"
        ).strip()

    def attr(path):
        return machine.succeed(f"cat /sys/bus/usb/devices/{path}").strip()

    # Runs a firmware VM to its end, or until done is printed, and returns its
    # serial console without escape sequences.
    def firmware(name, cmd, done=None, timeout=900):
        log = f"/tmp/{name}.log"
        machine.succeed(f"rm -f {log}")
        if done:
            machine.succeed(
                f"{cmd} -serial file:{log} & pid=$!;"
                f" for i in $(seq {timeout}); do"
                f" rg -q '{done}' {log} 2>/dev/null && break; kill -0 $pid || break; sleep 1; done;"
                " kill $pid; wait $pid || true",
                timeout=timeout + 60,
            )
        else:
            machine.succeed(f"timeout {timeout} {cmd} -serial file:{log}", timeout=timeout + 60)
        out = machine.succeed(f"cat {log}")
        out = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", out).replace("\r", "")
        print(f"--- {name} console ---\n{out}\n--- end {name} ---")
        # The debug host gets the device back once the VM lets it go.
        wait("lsusb -d 1d6b:0013")
        return out

    def ovmf(fd):
        machine.succeed(f"install -m 644 {fd}/FV/OVMF_VARS.fd /tmp/vars.fd")
        return (
            "qemu-system-x86_64 -machine q35 -accel tcg -m 512 -nodefaults -display none"
            f" -drive if=pflash,format=raw,unit=0,readonly=on,file={fd}/FV/OVMF_CODE.fd"
            " -drive if=pflash,format=raw,unit=1,file=/tmp/vars.fd "
            + PASSTHROUGH
        )

    def u_boot(build):
        return (
            "qemu-system-aarch64 -machine virt -cpu cortex-a57 -m 512 -nodefaults -display none"
            f" -bios {build}/u-boot.bin "
            + PASSTHROUGH
        )

    machine.wait_for_unit("multi-user.target")

    with subtest("dbc_msc is the replacement xhci-hcd's DbC function"):
        path = machine.succeed("modinfo -n xhci_hcd").strip()
        assert "/updates/" in path, path
        assert machine.succeed("cat /sys/module/xhci_hcd/parameters/dbc_msc").strip() == "Y"
        assert machine.succeed("cat /sys/module/xhci_hcd/parameters/dbc_msc_file").strip() == DISK
        machine.fail("ip link show dbc0")

    with subtest("the DbC enumerates as 1d6b:0013, a Diagnostic interface speaking Bulk-Only"):
        machine.succeed(f"install -D -m 644 ${dbc-msc-disk} {DISK}")
        wait("ls /sys/bus/pci/devices/*/dbc")
        # DbC has no interrupts; the driver polls every 64 ms when idle.
        machine.succeed(f"echo 1 > {dbc('dbc_poll_interval_ms')}")
        machine.succeed(f"echo enable > {dbc('dbc')}")
        wait("lsusb -d 1d6b:0013")
        wait(f"test $(cat {dbc('dbc')}) = configured")
        wait(f"dmesg | rg -q 'DbC MSC: {DISK}, 131072 blocks$'")
        dev = host_dev()
        intf = f"{dev}:1.0"
        assert attr(f"{dev}/speed") == "5000", attr(f"{dev}/speed")
        assert attr(f"{intf}/bInterfaceClass") == "dc"
        assert attr(f"{intf}/bInterfaceSubClass") == "02"
        assert attr(f"{intf}/bInterfaceProtocol") == "50"
        print(machine.succeed("lsusb -v -d 1d6b:0013"))

    # Its class is not Mass Storage, so no storage driver matches it.
    with subtest("stock Linux binds nothing to it"):
        machine.succeed("modprobe usb-storage", "sleep 2")
        machine.fail(f"test -e /sys/bus/usb/devices/{intf}/driver")

    with subtest("Linux's usb-storage reads and writes the disk once given the ID"):
        machine.succeed("echo 1d6b 0013 > /sys/bus/usb/drivers/usb-storage/new_id")
        wait(f"ls /sys/bus/usb/devices/{intf}/host*/target*/*/block/")
        disk = machine.succeed(
            f"ls /sys/bus/usb/devices/{intf}/host*/target*/*/block/"
        ).strip()
        machine.succeed("udevadm settle")
        print(machine.succeed(f"dmesg | rg -i 'usb-storage|{disk}|scsi' | tail -20"))
        machine.succeed(f"cmp /dev/{disk} {DISK}")
        print("BENCH dbc_msc read by usb-storage")
        print(machine.succeed(f"dd if=/dev/{disk} of=/dev/null bs=1M iflag=direct 2>&1"))
        wait(f"test -b /dev/{disk}1")
        machine.succeed("mkdir -p /mnt", f"mount /dev/{disk}1 /mnt")
        assert machine.succeed("cat /mnt/hello.txt").strip() == "DBC-MSC hello"
        machine.succeed("echo written by the debug host > /mnt/from-linux.txt", "umount /mnt")
        # On the target, the write is in the image.
        out = machine.succeed(f"mtype -i {DISK}@@1M ::/from-linux.txt").strip()
        assert out == "written by the debug host", out
        machine.succeed(
            "echo 1d6b 0013 > /sys/bus/usb/drivers/usb-storage/remove_id",
            f"echo {intf} > /sys/bus/usb/drivers/usb-storage/unbind",
        )
        machine.fail(f"test -e /sys/bus/usb/devices/{intf}/driver")

    with subtest("patched OVMF boots the UEFI shell from the DbC disk"):
        out = firmware("ovmf", ovmf("${ovmf-dbc-msc.fd}"))
        assert re.search(r"BdsDxe: starting Boot\w+ .* from \S+/USB\(", out), "no boot from USB"
        assert "DBC-MSC: UEFI shell started from the DbC disk" in out
        assert "DBC-MSC hello" in out
        # BootCurrent is the option the firmware booted; it must be the USB disk.
        m = re.search(r"BootCurrent' DataSize = 0x02\s+00000000: ([0-9A-F]{2}) ([0-9A-F]{2})", out)
        assert m, "no BootCurrent in the console"
        current = int(m.group(2), 16) << 8 | int(m.group(1), 16)
        m = re.search(rf"Variable: Boot{current:04X}\s+Desc\s+- (.*?)\n\s+DevPath\s+- (\S+)", out)
        assert m, f"no Boot{current:04X} in bcfg's dump"
        print(f"booted Boot{current:04X}: {m.group(1)} at {m.group(2)}")
        assert "/USB(" in m.group(2), m.group(2)

    # Its boot manager then waits for a key, so the VM is stopped there.
    with subtest("stock OVMF sees no disk"):
        none = "No bootable option or device was found"
        out = firmware("ovmf-stock", ovmf("${OVMF.fd}"), done=none, timeout=300)
        assert none in out, "the boot manager never gave up"
        assert "DBC-MSC" not in out
        assert "USB(" not in out

    with subtest("patched U-Boot finds the disk and runs its boot script"):
        out = firmware("u-boot", u_boot("${u-boot-dbc-msc}"))
        # `usb storage` lists it, from its INQUIRY and READ CAPACITY.
        assert re.search(r"Device 0: Vendor: Linux +Rev: 0.10 Prod: DbC Mass Storage", out)
        assert "Capacity: 64.0 MB = 0.0 GB (131072 x 512)" in out
        assert re.search(r"script +ready +usb_mass_ +1 .*/boot.scr", out), "no bootflow on the disk"
        assert "DBC-MSC: U-Boot ran boot.scr from usb 0:1" in out
        assert "DBC-MSC: nothing booted" not in out

    with subtest("stock U-Boot finds no disk"):
        out = firmware("u-boot-stock", u_boot("${u-boot-dbc-msc-unpatched}"))
        assert "No storage devices" in out
        assert "usb_mass_storage" not in out
        assert "DBC-MSC: nothing booted" in out

    with subtest("the target logged no warnings"):
        # Not `dmesg | rg -q` under machine.fail(): see vm-dbc.
        kmsg = machine.succeed("dmesg")
        assert "BUG:" not in kmsg and "WARNING:" not in kmsg, kmsg
  '';
}
