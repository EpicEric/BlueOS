# BlueOS running in Podman on a NixOS host: the container layout install.sh
# produces on Raspbian, with NixOS owning the operating system underneath.
#
# Only the bootstrap container is NixOS's business, and only its creation. That
# container is the same one install.sh creates: it reads startup.json and runs
# blueos-core itself, so the version chooser and the factory reset keep working
# by rewriting that file and restarting the container, exactly as on Raspbian.
#
# That is also why this does not use virtualisation.oci-containers, which removes
# and re-creates its container on every start. The version chooser switches
# bootstrap by renaming the container to bootstrap-backup and creating a new one
# under the old name, and remove-and-run on boot would silently undo that. This
# mirrors install.sh instead: `podman create` once, `podman start` every boot.
#
# Podman rather than Docker because of the image store. `additionalimagestores`
# lets a read-only store be added as lower layers, so the images a card carries
# are never unpacked: the squashfs is mounted and its layers are used in place.
# A pull or load of an image already in that store reuses those layers instead
# of extracting them, and the writable store stays at a few hundred kilobytes.
# Docker has no such option, so on Docker every card has to unpack the whole
# store once into /var/lib/docker, which is most of a three-minute first boot.
#
# Podman serves the Docker API on the same /run/docker.sock, and the version
# chooser and bootstrap only ever speak that API, so the BlueOS side of this is
# unchanged.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.blueos;
  inherit (lib)
    mkDefault
    mkIf
    ;

  podman = config.virtualisation.podman.package;

  container = "blueos-core";

  # Podman qualifies an unqualified name with localhost/, so tagging with
  # "bluerobotics/blueos-core" would create localhost/bluerobotics/blueos-core
  # next to the docker.io/... name the store's images carry, and BlueOS would
  # list the same version twice under two repositories. Everything here names
  # the repository the way the archive does.
  qualify =
    name:
    let
      head = lib.head (lib.splitString "/" name);
    in
    if lib.hasInfix "/" name then
      (
        if lib.hasInfix "." head || lib.hasInfix ":" head || head == "localhost" then
          name
        else
          "docker.io/${name}"
      )
    else
      "docker.io/library/${name}";

  coreRepository = qualify cfg.container.coreImage;

  # The image this generation runs, the mutable pointer the container starts
  # from, and the rollback target the version chooser reports.
  pinned = "${coreRepository}:${cfg.container.tag}";
  current = "${coreRepository}:current";
  factory = "${coreRepository}:factory";

  # Which generation was last converged onto `current`. Manual tag moves have to
  # survive reboots, so the converge step only acts when this records a
  # different generation than the one running.
  appliedMarker = "/var/lib/blueos/updates/applied-container";

  # What the services check to recognise a NixOS host. NixOS does not create
  # /etc/NIXOS itself, so it is written as an empty file and bound; keeping it a
  # top-level entry avoids nesting one bind inside the /etc/blueos bind.
  nixosMarker = "/etc/NIXOS";

  # What the container sees of the host, taken from bootstrap/startup.json.default
  # rather than restated, so the two deployments keep binding the same things.
  # Only the differences are applied on top:
  #
  #   - /etc/blueos carries release.json, and so the image the generation names.
  #     Without it the converge step has nothing to read.
  #   - the marker above, read-only.
  #   - configDir, the host directory the bootstrap used to bind to
  #     /root/.config. EnvironmentManager persists settings there.
  startupBinds = (builtins.fromJSON (builtins.readFile "${cfg.source}/bootstrap/startup.json.default")).core.binds;

  coreBinds =
    startupBinds
    // {
      "/etc/blueos" = {
        bind = "/etc/blueos";
        mode = "rw";
      };
      "${nixosMarker}" = {
        bind = nixosMarker;
        mode = "ro";
      };
      "${configDir}" = {
        bind = "/root/.config";
        mode = "rw";
      };
    };

  volumeArg = hostPath: spec: " --volume ${lib.escapeShellArg "${hostPath}:${spec.bind}:${spec.mode}"}";

  # The container ran privileged under the bootstrap and still has to: it binds
  # /dev and /sys and the services reach host hardware through them.
  #
  # Environment variables set at runtime, such as MAV_SYSTEM_ID, are persisted by
  # EnvironmentManager in the directory bound to /root/.config, and handed back
  # as an --env-file. The bootstrap used to read them out of startup.json, which
  # does not exist here.
  #
  # The two sides see the same file under different paths because the host
  # directory is bound over /root/.config: written as /root/.config/environment
  # inside, read as configDir/environment outside.
  configDir = "/root/.config/blueos/config";
  environmentInContainer = "/root/.config/environment";
  environmentOnHost = "${configDir}/environment";

  # The images the card carries, already unpacked into a Podman store. When this
  # is present there is nothing to load or pull, so the truncation checks below
  # are not needed.
  #
  # The store is built from whatever blueos-release names, so this is the switch
  # that decides whether a card mounts its images or unpacks them on first boot.
  bakedStore = pkgs.callPackage ../../packages/blueos-podman-store {
    inherit (cfg.container) images;
  };

  # Where bakedStore is mounted. Naming it rather than deriving it keeps the
  # storage.conf drop-in, the mount unit and the bootstrap unit in agreement.
  storeMount = "/run/blueos-store";

  # The container's entrypoint, used to prove an image's layers resolved rather
  # than merely that its record exists. A truncated load leaves it empty.
  coreSentinel = "/usr/bin/start-blueos-core";

  # Only needed when the card carries archives rather than a store.
  pullScript = ''
    # A pull can be cut short the same way a load can, so a truncated image is
    # dropped and fetched again rather than trusted. Anything load() already
    # proved good is skipped, since verifying it again would start a container
    # for nothing.
    if ! grep -qxF ${pinned} "$verified"; then
      if have ${pinned} && ! intact ${pinned} ${coreSentinel}; then
        echo "Removing truncated ${pinned}" >&2
        podman image rm --force ${pinned} > /dev/null
      fi
      if ! have ${pinned}; then
        podman pull ${pinned}
      fi
    fi
  '';

  # The writable store outlives the read-only one. Changing the release swaps
  # the squashfs a card mounts while /var/lib/containers keeps the layers and
  # the image records built against the old one: every container's writable
  # layer is parented on the image it was created from, and a `pull` or a
  # `commit_version` can leave a record whose layers exist only in the store
  # that is gone. Podman then calls the container's image unknown and refuses
  # to start it, and a stale writable record can also shadow a name the store
  # still provides, so the name resolves and then fails on its layers.
  #
  # `system check` drops the records, but not while a container names them, so
  # the containers go first. Only a container whose image is genuinely missing
  # is removed: one on a self-contained image, such as a commit the user made,
  # still resolves and is left alone. `--quick` skips reading the layer
  # contents, which keeps this cheap enough to run on every boot.
  reconcileStore = ''
    podman ps --all --format '{{.ID}} {{.ImageID}}' | while read -r id image; do
      if [ -z "$image" ] || have "$image"; then
        continue
      fi
      echo "Removing container $id, whose image this card no longer carries" >&2
      podman rm --force "$id" > /dev/null || true
    done
    podman system check --quick --repair > /dev/null 2>&1 || true
  '';

  # Load and truncation detection, only needed when the card does not carry a
  # pre-built store. Kept as one string so the install script does not have to
  # carry dead branches.
  loadMachinery = ''
    # An interrupted load leaves a present but truncated image, which `podman
    # image inspect` reports as healthy: the layer is there, its contents are
    # not. `test -s` inside the image answers it with an exit code, so nothing
    # is printed. That matters because container output goes to the journal:
    # reading the file out to measure it would dump the entrypoint into the
    # journal on every boot, and no log driver is asked to keep it.
    intact() {
      have "$1" || return 1
      podman run --rm --log-driver=none --entrypoint /bin/sh "$1" -c "test -s '$2'" > /dev/null 2>&1
    }

    # Images this boot has already proven good, so the pull loop below does not
    # pay for verifying them a second time.
    verified=$(mktemp)
    trap 'rm -f "$verified"' EXIT

    # Stamps live here; the directory also exists as a tmpfiles rule, but the
    # stamp is written by this unit and must not depend on rule ordering.
    mkdir -p /root/.config/blueos

    # A stamp records which archive a tag's image came from, and the id it had
    # once the load finished. Keying it on the archive's store path is what
    # makes a rebuilt card reload: a new archive is a new path, which no
    # existing stamp covers, where comparing tags alone would keep serving the
    # image an older archive left behind.
    #
    # The stamp and `intact` answer different questions and neither replaces
    # the other: the stamp says the tag came from this archive, `intact` says
    # the bytes survived. A truncated image keeps its id, so an id match alone
    # would vouch for a file that is empty.
    load() {
      local image=$1 archive=$2 sentinel=$3
      local stamp=/root/.config/blueos/.loaded-$(basename "$archive")
      local expected id

      expected=$(cat "$stamp" 2> /dev/null || true)
      id=$(podman image inspect -f '{{.Id}}' "$image" 2> /dev/null || true)
      if [ -n "$expected" ] && [ "$id" = "$expected" ] && intact "$image" "$sentinel"; then
        echo "$image" >> "$verified"
        return 0
      fi

      # Absent, truncated, or left over from another archive. Removed by id,
      # not by tag: `:factory` is another tag on the same image, so removing
      # only `$image` would untag it and leave the damaged layers in place for
      # `load` to reuse. Dropping the id is what forces a real re-unpack.
      if have "$image"; then
        echo "Removing $image, which is not what $archive provides" >&2
        podman image rm --force "$(podman image inspect -f '{{.Id}}' "$image")" > /dev/null
      fi
      rm -f "$stamp"

      podman load --input "$archive"
      if ! intact "$image" "$sentinel"; then
        echo "error: $image is still truncated after loading $archive" >&2
        podman image rm --force "$image" > /dev/null || true
        return 1
      fi
      podman image inspect -f '{{.Id}}' "$image" > "$stamp"
      echo "$image" >> "$verified"
    }
  '';

  # Brings the store to the state this boot needs, then points `current` at the
  # image the running generation names.
  prepareScript = ''
    set -e
    have() { podman image inspect "$1" > /dev/null 2>&1; }

    # The container is always given an --env-file, so it has to exist even when
    # nothing was ever set. Empty means no overrides.
    mkdir -p $(dirname ${environmentOnHost})
    touch ${environmentOnHost}

    ${lib.optionalString (bakedStore == null) loadMachinery}

    ${lib.optionalString (bakedStore == null) ''
      ${lib.concatMapStringsSep "\n" (image: ''
        load ${qualify image.image} ${image.archive} ${coreSentinel}
      '') cfg.container.images}

      ${pullScript}
    ''}

    ${lib.optionalString (bakedStore != null) reconcileStore}

    # The image the running generation names. release.json is part of the
    # generation, so activating one changes what this reads and rolling back
    # changes it back: that is the whole mechanism.
    desired=$(sed -n 's/.*"container":"\([^"]*\)".*/\1/p' /etc/blueos/release.json)
    if [ -z "$desired" ]; then
      echo "the running generation names no container image, leaving current alone" >&2
      exit 0
    fi

    # Only converge when the generation changed. A manual
    # 'podman tag <new> current' has to survive reboots, and re-applying the
    # generation's image on every boot would silently undo it.
    running=$(readlink -f /run/current-system)
    if [ "$(cat ${appliedMarker} 2>/dev/null || true)" = "$running" ]; then
      exit 0
    fi

    if ! have "$desired"; then
      echo "the running generation names $desired, which is not in the store" >&2
      echo "leaving current alone so the container can still start" >&2
      exit 0
    fi

    # The gate showed a tag on a read-only-store image *moves* the name rather
    # than adding a second one, so this is safe to repeat.
    podman tag "$desired" ${current} > /dev/null

    # A writable record can outlive the store it was built against: the card
    # carries a new squashfs, the record still owns the name, and its layers are
    # in the old one. It resolves and then fails to run. Re-tagging does not
    # help because the name is not the problem, so the record is dropped by id
    # and the tag re-applied from the read-only original.
    #
    # Testing "does it run" rather than "is it a duplicate" is what makes this
    # cover every version of that staleness, including one this code cannot
    # predict.
    if ! podman run --rm --log-driver=none --entrypoint /bin/sh ${current} \
      -c "test -s ${coreSentinel}" > /dev/null 2>&1; then
      echo "${current} does not run, dropping the writable record holding it" >&2
      stale=$(podman image inspect -f '{{.Id}}' ${current} 2>/dev/null || true)
      if [ -n "$stale" ]; then
        podman image rm --force "$stale" > /dev/null 2>&1 || true
      fi
      podman tag "$desired" ${current} > /dev/null
    fi

    mkdir -p $(dirname ${appliedMarker})
    printf '%s\n' "$running" > ${appliedMarker}
  '';
in
{
  imports = [
    ./options.nix
    ./host.nix
    # The generation records which image it runs, which is what the converge
    # step reads. Without this the guest has no release.json at all.
    ./version.nix
  ];

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.all (image: qualify image.image == pinned) cfg.container.images;
        message = "Every image in services.blueos.container.images has to be the one container.coreImage and container.tag name, since a loaded archive keeps its own tag rather than taking the one it is started from.";
      }
      {
        # A generation that names an image nothing ships would boot into a
        # converge step with nothing to point `current` at.
        assertion = cfg.container.containerImage != null;
        message = "A guest needs services.blueos.container.containerImage set, because it records which image the generation runs.";
      }
    ];

    # The generation's own answer to "which image do I run". Defaulted from the
    # tag the card ships, so a build that says nothing still names something.
    services.blueos.container.containerImage = mkDefault pinned;

    # rpi/common.nix gives both deployments a bootcount U-Boot, but only
    # native.nix imports rollback.nix, which is what writes the good.conf its
    # altbootcmd boots and what clears /bootcount. Left alone, a guest card
    # counts up in /bootcount until it passes the boot limit and then fails to
    # boot with no fallback, so the guest takes the same U-Boot without the
    # bootcount support.
    hardware.raspberry-pi.firmware.uboot.package = lib.mkForce (
      pkgs.callPackage ../../packages/uboot-rpi { bootcount = false; }
    );

    # The store replaces the archives rather than joining them: once it is
    # mounted there is nothing left to `podman load`, so shipping the archives
    # too would just duplicate the same layers on the card.
    sdImage.storePaths =
      if bakedStore != null then [ bakedStore ] else map (image: image.archive) cfg.container.images;

    # Podman serves the Docker API on /run/docker.sock, which is the only
    # interface the bootstrap and the version chooser use.
    virtualisation = {
      podman = {
        enable = mkDefault true;
        dockerCompat = mkDefault true;
        dockerSocket.enable = mkDefault true;
        defaultNetwork.settings.dns_enabled = mkDefault true;
      };
      containers = {
        enable = mkDefault true;
        containersConf.settings.engine = {
          compose_warning_logs = mkDefault false;
          # By default, Podman binds ports without listening,
          # making services undiscoverable by helper
          force_port_listen = mkDefault true;
        };
        registries.settings.unqualified-search-registries = mkDefault [ "docker.io" ];
        # Rootful only: the store is a system-wide mount, and rootless Podman has
        # its own graphroot with different ownership.
        storage.rootful.settings.storage.options.additionalimagestores = mkIf (bakedStore != null) [
          storeMount
        ];
      };
    };

    environment.sessionVariables.CONTAINER_HOST = "unix:///var/run/docker.sock";

    services.journald.settings.Journal.Storage = "persistent";

    environment.etc."dhcpcd.conf".text = "";

    # The marker the services check to recognise this deployment, bound into the
    # container at /etc/NIXOS.
    environment.etc."NIXOS".text = "";

    systemd.tmpfiles.rules = [
      "d /root/.config/blueos/bootstrap 0755 root root -"
      "d /root/.config/blueos/config 0755 root root -"
      "d /var/lib/blueos/updates 0755 root root -"
      "d /root/.docker 0755 root root -"
      "d /root/.majortom 0755 root root -"
      "d /home/${cfg.user.name}/.docker 0755 ${cfg.user.name} users -"
      "d /run/wpa_supplicant 0755 root root -"
      "d /tmp/wpa_playground 0755 root root -"
      "L /etc/resolv.conf.host - - - - /etc/resolv.conf"
    ];

    systemd.services = {
      # On a card that carries its images there is nothing to pull, so waiting
      # for a DHCP round trip before the container may start buys nothing: that
      # was measured at 19.7s on a Pi 4, over half of userspace. A card built
      # for `offline = false` keeps it, since that one really does pull.
      NetworkManager-wait-online.enable = mkDefault (bakedStore == null);

      # Separate from the container because it has to finish before `podman run`
      # names an image, and on a card carrying archives that takes minutes. The
      # container unit must not be in "activating" meanwhile, or
      # multi-user.target waits for it.
      blueos-core-prepare = {
        description = "Prepare the BlueOS image store and point current at the generation's image";
        wantedBy = [ "multi-user.target" ];
        before = [ "blueos-core.service" ];
        after =
          [
            "podman.service"
            "local-fs.target"
          ]
          ++ lib.optional (bakedStore != null) "blueos-podman-store.service";
        requires = [ "podman.service" ];
        path = [ podman ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          TimeoutStartSec = 0;
        };
        script = prepareScript;
      };

      # systemd owns the container, so Restart= replaces the supervisor the
      # bootstrap used to be. `--rm` creates it fresh from `current` on every
      # start, which is what makes a tag moved by hand take effect on restart
      # instead of being masked by a container created earlier.
      blueos-core = {
        description = "BlueOS core";
        wantedBy = [ "multi-user.target" ];
        after = [
          "podman.service"
          "blueos-core-prepare.service"
        ];
        requires = [
          "podman.service"
          "blueos-core-prepare.service"
        ];
        path = [ podman ];
        serviceConfig = {
          Type = "exec";
          Restart = "always";
          RestartSec = 5;
          TimeoutStartSec = 0;
          TimeoutStopSec = 60;
          ExecStart =
            "${podman}/bin/podman run --rm --name ${container} --network host --privileged"
            + " --env ${lib.escapeShellArg "BLUEOS_ENVIRONMENT_FILE=${environmentInContainer}"}"
            + " --env-file ${environmentOnHost}"
            + lib.concatStrings (lib.mapAttrsToList volumeArg coreBinds)
            + " "
            + current;
        };
      };

      sshd = {
        after = [ "systemd-tmpfiles-setup.service" ];
        wants = [ "systemd-tmpfiles-setup.service" ];
      };
    }
    // lib.optionalAttrs (bakedStore != null) {
      # The store ships as one squashfs file: /nix/store canonicalises modes and
      # drops xattrs, and both are load-bearing in an overlay layer, so the
      # directory cannot be shipped directly. Mounting the file also avoids
      # writing 1.5GB into /var/lib/containers/storage on first boot.
      #
      # The mount is what makes the store visible, so it has to happen before
      # anything asks Podman about an image. Every podman invocation reads
      # storage.conf, and that file names this path; a missing mount is an
      # error rather than an empty store.
      blueos-podman-store = {
        description = "Mount the BlueOS image store for Podman";
        wantedBy = [
          "podman.socket"
          "podman.service"
        ];
        before = [
          "podman.socket"
          "podman.service"
        ];
        # Podman reading storage.conf with this path absent is an error rather
        # than an empty store, so the ordering and the dependency are the same
        # edge.
        requiredBy = [
          "podman.socket"
          "podman.service"
        ];
        # Without this the unit takes After=basic.target, and since podman.socket
        # is required to start after this unit while sockets.target is what
        # pulls both in, systemd finds a cycle and deletes the podman.socket job.
        # No socket means no docker.sock, so every podman call fails.
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        # The unit's PATH is otherwise empty; mount and mountpoint come from
        # util-linux.
        path = [ pkgs.util-linux ];
        script = ''
          set -e
          mkdir -p ${storeMount}
          mountpoint -q ${storeMount} && exit 0
          mount -t squashfs -o loop,ro ${bakedStore}/store.sqfs ${storeMount}
        '';
      };
    };
  };
}
