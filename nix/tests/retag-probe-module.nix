# A guest image whose only job is to answer one question about the image store,
# so it can be flashed to a card and read back.
#
#   Can an image from the read-only squashfs store be re-pointed with
#   `podman tag` and still run?
#
# nix/packages/blueos-podman-store/synth-store.sh says a tag of such an image is
# copied into the writable store, which has none of its layers, "so the image
# lists but cannot run". The Podman-guest redesign depends on the opposite, and
# the sandbox this was written in has no capabilities to test it. This runs the
# experiment on real hardware instead.
#
# The result is written to /boot/firmware/RETAG-PROBE.txt on the FAT partition,
# so a card pulled out of the Pi reads on any computer. Flash, boot, copy the
# file off, reboot once, copy it off again: the second copy says whether the
# pointer survived.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  probe = pkgs.writeShellApplication {
    name = "blueos-retag-probe";
    runtimeInputs = [
      pkgs.podman
      pkgs.coreutils
      pkgs.util-linux
      pkgs.gnugrep
      pkgs.findutils
    ];
    text = builtins.readFile ./retag-probe.sh;
  };
in
{
  # The bootstrap's own start script runs `podman system check --quick --repair`
  # and drops container records whose image it cannot resolve. That is exactly
  # the machinery this probe is measuring, so leaving it running would race the
  # experiment and could delete the records it just created. The store mount is
  # pulled in by podman itself, so disabling this does not take the images away.
  systemd.services.blueos-bootstrap.wantedBy = lib.mkForce [ ];

  systemd.services.blueos-retag-probe = {
    description = "Probe whether a read-only-store image can be re-pointed";
    wantedBy = [ "multi-user.target" ];

    # The store has to be mounted before podman can see anything, and podman has
    # to be up before an image can be tagged or run.
    after = [
      "blueos-podman-store.service"
      "podman.service"
      "local-fs.target"
    ];
    wants = [ "blueos-podman-store.service" ];
    requires = [ "podman.service" ];

    path = [ config.virtualisation.podman.package ];

    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      # Report every step even when one fails; the script handles its own exit.
      TimeoutStartSec = "10min";
      ExecStart = lib.getExe probe;
    };
  };

  # The card has no console. This makes the verdict reachable over SSH as well
  # as by pulling the card.
  environment.systemPackages = [ probe ];

  # Distinguishes the file from an ordinary guest build, which it otherwise
  # shares a name with. Deliberately not built from the version metadata: a
  # guest does not carry one, so it would read as "unknown".
  image.baseName = lib.mkForce "blueos-${config.services.blueos.board}-guest-retag-probe";

  # Kept off the ext4 root so it survives being read on another machine.
  systemd.tmpfiles.rules = [
    "d /boot/firmware 0755 root root -"
  ];
}
