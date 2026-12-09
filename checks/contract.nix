{ self, pkgs }:

let
  seed = pkgs.runCommand "windbreak-spike-seed" {
    nativeBuildInputs = [
      pkgs.cdrkit
      pkgs.openssl
      pkgs.python3
    ];
  } ''
    mkdir -p $out/iso
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
      -pkeyopt ec_param_enc:named_curve -nodes -days 1 -subj /CN=spike \
      -keyout $out/tls.key -out $out/tls.crt 2>/dev/null
    cp $out/tls.crt $out/iso/tls.crt
    cp $out/tls.key $out/iso/tls.key
    printf 'test-key\n' >$out/key
    printf 'lab-admin:x:1000:1000:Lab Admin:/home/user:/bin/bash\n' >$out/passwd
    printf 'lab-admin:x:1000:\n' >$out/group
    cat >$out/session.env <<'EOF'
    HOME=/home/user
    KYBER_OIDC_ISSUER=https://id.invalid/realms/test
    KYBER_OIDC_CLIENT_ID=windbreak-desktop
    KYBER_OIDC_ALLOWED_IDENTIFIERS=test-subject
    KYBER_TLS_CERT=/run/kyber-tls/tls.crt
    KYBER_TLS_KEY=/run/kyber-tls/tls.key
    EOF
    python3 - "$out" <<'PY'
    import base64, json, pathlib, sys
    out = pathlib.Path(sys.argv[1])
    def cloud_file(path, source, mode):
        return {"path": path, "encoding": "b64", "owner": "root:user",
                "permissions": mode,
                "content": base64.b64encode((out / source).read_bytes()).decode()}
    files = [
        cloud_file("/etc/windbreak/session.env", "session.env", "0440"),
        cloud_file("/run/windbreak/identity/passwd", "passwd", "0444"),
        cloud_file("/run/windbreak/identity/group", "group", "0444"),
        cloud_file("/run/windbreak/keyring/key", "key", "0440"),
        cloud_file("/run/kyber-tls/tls.crt", "tls.crt", "0440"),
        cloud_file("/run/kyber-tls/tls.key", "tls.key", "0440"),
    ]
    (out / "iso/user-data").write_text("#cloud-config\n" + json.dumps({"write_files": files}))
    PY
    cat >$out/iso/meta-data <<'EOF'
    instance-id: iid-windbreak-spike
    local-hostname: spike
    EOF
    cat >$out/iso/network-config <<'EOF'
    version: 2
    ethernets:
      lan:
        match:
          macaddress: '52:54:00:12:34:56'
        addresses: [192.168.1.10/24]
        routes:
          - to: 0.0.0.0/0
            via: 192.168.1.2
        nameservers:
          addresses: [192.168.1.3]
    EOF
    genisoimage -quiet -volid cidata -joliet -rock -o $out/seed.iso $out/iso
  '';

  invalidSeed = pkgs.runCommand "windbreak-spike-invalid-seed" {
    nativeBuildInputs = [ pkgs.cdrkit ];
  } ''
    mkdir -p $out/iso
    cp ${seed}/iso/meta-data ${seed}/iso/network-config $out/iso/
    printf '#cloud-config\nwrite_files: []\n' >$out/iso/user-data
    genisoimage -quiet -volid cidata -joliet -rock -o $out/seed.iso $out/iso
  '';

  emptyHome = pkgs.runCommand "windbreak-spike-empty-home" { } ''
    dd if=/dev/zero of=$out bs=1M count=16 status=none
  '';

  unsafeHomes = pkgs.runCommand "windbreak-spike-unsafe-homes" {
    nativeBuildInputs = [
      pkgs.dosfstools
      pkgs.e2fsprogs
    ];
  } ''
    # One "out" directory: stdenv's setup needs an output named out (or dev).
    mkdir $out
    dd if=/dev/zero of=$out/vfat.img bs=1M count=16 status=none
    mkfs.vfat -F 16 -n FOREIGN $out/vfat.img
    dd if=/dev/zero of=$out/wrong-label.img bs=1M count=16 status=none
    mkfs.ext4 -q -F -L not-windbreak $out/wrong-label.img
  '';

  spikeNode = {
    imports = with self.nixosModules; [
      appliance
      session
      image-incus-vm
      ../profiles/spike.nix
    ];
    virtualisation.graphics = false;
    virtualisation.qemu.forceAccel = pkgs.lib.mkForce true;
  };
  virtioScsiController = "-device virtio-scsi-pci,id=scsi0";
in
pkgs.testers.nixosTest {
  name = "windbreak-spike-contract";

  nodes = {
    spike = {
      imports = [ spikeNode ];
      virtualisation.qemu.options = [
        virtioScsiController
        # The overlay survives the guest's Ctrl+Alt+Delete reboot; the store source stays unchanged.
        "-drive file=${emptyHome},if=none,id=home,format=raw,snapshot=on"
        "-device scsi-hd,drive=home,serial=incus_home,bus=scsi0.0"
        "-drive file=${seed}/seed.iso,if=none,id=seed,media=cdrom,readonly=on,format=raw"
        "-device scsi-cd,drive=seed,bus=scsi0.0"
      ];
    };
    virtioBlk = {
      imports = [ spikeNode ];
      virtualisation.qemu.options = [
        "-drive file=${emptyHome},if=none,id=home,format=raw,snapshot=on"
        "-device virtio-blk-pci,drive=home,serial=incus_home"
        "-cdrom ${seed}/seed.iso"
      ];
    };
    noDisc = {
      imports = [ spikeNode ];
      windbreak.session.homeRequired = false;
    };
    invalidDisc = {
      imports = [ spikeNode ];
      virtualisation.qemu.options = [ "-cdrom ${invalidSeed}/seed.iso" ];
    };
    lateDevices = {
      imports = [ spikeNode ];
      windbreak.session.deviceTimeout = 120;
      virtualisation.qemu.options = [ virtioScsiController ];
    };
    foreignHome = {
      imports = [ spikeNode ];
      virtualisation.qemu.options = [
        virtioScsiController
        "-cdrom ${seed}/seed.iso"
      ];
    };
    wrongLabelHome = {
      imports = [ spikeNode ];
      virtualisation.qemu.options = [
        virtioScsiController
        "-cdrom ${seed}/seed.iso"
      ];
    };
  };

  testScript = ''
    from datetime import timedelta
    import shutil

    scsi_home = "/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_incus_home"
    virtio_home = "/dev/disk/by-id/virtio-incus_home"


    def monitor(machine, command):
        reply = machine.send_monitor_command(command)
        print(reply)
        assert "Error" not in reply and "could not" not in reply, reply


    def assert_rejected_home(machine, source):
        machine.wait_for_unit("windbreak-seed.service")
        machine.wait_until_succeeds(
            "test $(systemctl show -p ActiveState --value windbreak-home.service) = failed"
        )
        home_image = machine.state_dir / "home.raw"
        shutil.copyfile(source, home_image)
        monitor(
            machine,
            f"drive_add 0 id=home,if=none,file={home_image},format=raw",
        )
        monitor(
            machine,
            "device_add scsi-hd,id=home-disk,drive=home,serial=incus_home,bus=scsi0.0",
        )
        machine.wait_until_succeeds(f"test -b {scsi_home}")
        before = machine.succeed(f"sha256sum {scsi_home}")
        machine.succeed("systemctl reset-failed windbreak-home.service")
        machine.fail("systemctl start windbreak-home.service")
        after = machine.succeed(f"sha256sum {scsi_home}")
        assert before == after
        machine.succeed(
            "journalctl -b -u windbreak-home.service | grep -q 'not blank or ext4 labelled'"
        )
        machine.succeed(
            "test $(systemctl show -p ActiveState --value windbreak-desktop) = inactive"
        )


    # No disc is an explicit successful outcome; this test profile permits no home.
    noDisc.wait_for_unit("windbreak-seed.service")
    noDisc.wait_for_unit("windbreak-home.service")
    noDisc.succeed("test $(systemctl show -p Result --value windbreak-seed.service) = success")
    noDisc.succeed("test $(systemctl show -p Result --value windbreak-home.service) = success")
    noDisc.succeed("journalctl -b -u windbreak-seed.service | grep -q 'no settings disc'")
    noDisc.succeed("journalctl -b -u windbreak-home.service | grep -q 'this profile permits'")
    noDisc.succeed("test ! -e /etc/windbreak/session.env")
    noDisc.succeed("test $(id -u user) = 1000")
    noDisc.succeed("test $(systemctl show -p ActiveState --value windbreak-desktop) = inactive")

    # A malformed disc and a missing required home fail visibly without stopping the VM.
    invalidDisc.wait_until_succeeds("test $(systemctl show -p ActiveState --value windbreak-seed.service) = failed")
    invalidDisc.wait_until_succeeds("test $(systemctl show -p ActiveState --value windbreak-home.service) = failed")
    invalidDisc.succeed("test $(systemctl show -p Result --value windbreak-seed.service) = exit-code")
    invalidDisc.succeed("test $(systemctl show -p ActiveState --value windbreak-desktop) = inactive")
    invalidDisc.succeed("journalctl -b -u windbreak-seed.service | grep -q 'windbreak-seed:'")
    invalidDisc.fail("journalctl -b -u windbreak-seed.service | grep -q 'Traceback'")
    invalidDisc.succeed("journalctl -b -u windbreak-home.service | grep -q 'required home disk'")
    invalidDisc.succeed("systemctl is-active multi-user.target")

    # Hotplug both devices only after their readers are waiting. The old path
    # conditions skipped the seed immediately and made this sequence impossible.
    lateDevices.wait_until_succeeds(
        "test $(systemctl show -p ActiveState --value windbreak-seed.service) = activating",
        timeout=timedelta(seconds=60),
    )
    monitor(
        lateDevices,
        "drive_add 0 id=seed,if=none,file=${seed}/seed.iso,format=raw,readonly=on,media=cdrom",
    )
    monitor(lateDevices, "device_add scsi-cd,id=seed-cd,drive=seed,bus=scsi0.0")
    lateDevices.wait_for_unit("windbreak-seed.service")
    lateDevices.wait_until_succeeds(
        "test $(systemctl show -p ActiveState --value windbreak-home.service) = activating",
        timeout=timedelta(seconds=60),
    )
    home_image = lateDevices.state_dir / "home.raw"
    shutil.copyfile("${emptyHome}", home_image)
    monitor(
        lateDevices,
        f"drive_add 0 id=home,if=none,file={home_image},format=raw",
    )
    monitor(
        lateDevices,
        "device_add scsi-hd,id=home-disk,drive=home,serial=incus_home,bus=scsi0.0",
    )
    lateDevices.wait_for_unit("windbreak-home.service")
    lateDevices.wait_for_unit("windbreak-desktop.service")
    lateDevices.succeed("test -f /etc/windbreak/session.env")
    lateDevices.succeed(f"test $(blkid -o value -s LABEL {scsi_home}) = windbreak-home")
    lateDevices.succeed("findmnt -n -o FSTYPE /home/user | grep -qx ext4")

    # The alternate bus is covered with its disk present at boot, not hotplugged.
    virtioBlk.wait_for_unit("windbreak-seed.service")
    virtioBlk.wait_for_unit("windbreak-home.service")
    virtioBlk.wait_for_unit("windbreak-desktop.service")
    virtioBlk.succeed(f"test $(blkid -o value -s LABEL {virtio_home}) = windbreak-home")
    virtioBlk.succeed("findmnt -n -o FSTYPE /home/user | grep -qx ext4")

    assert_rejected_home(foreignHome, "${unsafeHomes}/vfat.img")
    assert_rejected_home(wrongLabelHome, "${unsafeHomes}/wrong-label.img")

    # The driver starts QEMU with -no-reboot unless told otherwise; the persistence check below
    # reboots this node.
    spike.start(allow_reboot=True)
    spike.wait_for_unit("windbreak-seed.service")
    spike.wait_for_unit("windbreak-identity.service")
    spike.wait_for_unit("windbreak-home.service")
    spike.wait_for_unit("windbreak-desktop.service")
    spike.wait_until_succeeds("hostname | grep -qx spike")

    # Exact operator write_files paths, modes, owners, and identity.
    spike.succeed("test $(stat -c '%a:%u:%g' /etc/windbreak/session.env) = 440:0:1000")
    for path in ("/run/windbreak/identity/passwd", "/run/windbreak/identity/group"):
        spike.succeed(f"test $(stat -c '%a:%u:%g' {path}) = 444:0:1000")
    for path in ("/run/windbreak/keyring/key", "/run/kyber-tls/tls.crt", "/run/kyber-tls/tls.key"):
        spike.succeed(f"test $(stat -c '%a:%u:%g' {path}) = 440:0:1000")
    spike.succeed("getent passwd 0 | grep -q '^root:'")
    spike.succeed("getent passwd 1000 | grep -q '^lab-admin:'")
    spike.succeed("getent group 1000 | grep -q '^lab-admin:'")

    # MAC-matched static address, default route, and nameserver.
    spike.succeed("ip -4 addr show | grep -q '192.168.1.10/24'")
    spike.succeed("ip route | grep -q '^default via 192.168.1.2'")
    spike.succeed("resolvectl status | grep -q '192.168.1.3'")

    # A blank whole disk is formatted once and mounted with the contract flags.
    spike.succeed(f"test $(blkid -o value -s LABEL {scsi_home}) = windbreak-home")
    spike.succeed("findmnt -n -o FSTYPE /home/user | grep -qx ext4")
    spike.succeed("findmnt -n -o OPTIONS /home/user | grep -q nosuid")
    spike.succeed("findmnt -n -o OPTIONS /home/user | grep -q nodev")
    spike.succeed("test $(stat -c '%u:%g' /home/user) = 1000:1000")
    spike.succeed("test $(ps -o uid= -p $(systemctl show -p MainPID --value windbreak-desktop) | tr -d ' ') = 1000")
    pid = "$(systemctl show -p MainPID --value windbreak-desktop)"
    for path in ("/etc", "/usr", "/nix"):
        spike.fail(f"nsenter -t {pid} -m touch {path}/read-only-test")

    # The placeholder serves the disc's certificate and the readiness agent.
    spike.succeed("${pkgs.python3}/bin/python3 - <<'PY'\nimport http.client, json, ssl\nctx = ssl.create_default_context(cafile='/run/kyber-tls/tls.crt')\nctx.check_hostname = False\npage = http.client.HTTPSConnection('127.0.0.1', 8443, context=ctx, timeout=5)\npage.request('GET', '/webclient/')\nresponse = page.getresponse()\nassert response.status == 200\nassert b'NixOS spike' in response.read()\nagent = http.client.HTTPConnection('127.0.0.1', 8444, timeout=5)\nagent.request('GET', '/state')\nresponse = agent.getresponse()\nassert response.status == 200\nassert json.loads(response.read()) == {'attached': False}\nPY")
    import re
    listeners = spike.succeed("ss -lntupH")
    ports = {
        int(port)
        for line in listeners.splitlines()
        if "127.0.0." not in line and "[::1]" not in line
        for port in re.findall(r":(\d+)\s", line)
    }
    assert ports == {8443, 8444}, listeners

    # The same second disk survives a reboot without being formatted again.
    spike.succeed("echo persisted >/home/user/w0-persistence")
    spike.reboot()
    spike.wait_for_unit("windbreak-desktop.service")
    spike.succeed("grep -qx persisted /home/user/w0-persistence")

    # Losing the desktop process ends the VM within the operator's stop budget.
    spike.succeed("kill -TERM $(systemctl show -p MainPID --value windbreak-desktop)")
    spike.wait_for_shutdown(timeout=timedelta(seconds=90))
  '';
}
