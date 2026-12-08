# BlueOS running in Podman on a NixOS host, with NixOS owning the operating
# system underneath.
#
# Systemd starts the core container from whatever the `current` tag names. Each
# generation records its image in release.json, so activating one moves `current`
# and rolling back moves it back: the generation is the version, the tag is the
# live pointer.
#
# `podman run --rm` rather than virtualisation.oci-containers because `current`
# moves outside generation switches, and re-creating the container from a
# declared image would undo that.
#
# Podman rather than Docker because `additionalimagestores` lets a read-only
# store be added as lower layers, so the images a card carries are never
# unpacked. Docker has no equivalent, so every Docker card unpacks the whole
# store once into /var/lib/docker.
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

  # The image this generation runs, and the mutable pointer the container starts
  # from.
  pinned = "${coreRepository}:${cfg.container.tag}";
  current = "${coreRepository}:current";

  # Which generation was last converged onto `current`. Manual tag moves have to
  # survive reboots, so the converge step only acts when this records a
  # different generation than the one running.
  appliedMarker = "/var/lib/blueos/updates/applied-container";

  # The image under a deadline, so that restarting the container does not restart
  # the clock. Cleared when a rollback rejects it, so the same image can be tried
  # again.
  judgedImage = "/var/lib/blueos/updates/judged-image";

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
  # Null when the card carries no images, which is what `offline = false` asks
  # for: there is nothing to pack, and the boot pulls instead.
  bakedStore =
    if cfg.container.images == [ ] then
      null
    else
      pkgs.callPackage ../../packages/blueos-podman-store {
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

  # Points `current` at the image the running generation names. Separate from the
  # boot-time prepare so that a rollback can run exactly the same convergence
  # without going through the once-per-generation marker below.
  converge = pkgs.writeShellApplication {
    name = "blueos-core-converge";
    runtimeInputs = [ podman pkgs.coreutils pkgs.gawk ];
    text = ''
      desired=$1
      if [ -z "$desired" ]; then
        echo "the running generation names no container image, leaving current alone" >&2
        exit 0
      fi

      # Resolve the name against the store's own copy rather than against
      # whatever podman happens to report first. A writable record left by an
      # earlier boot can own the same name at a different id, and after the
      # card's store is replaced that id is the previous build: tagging by name
      # would then converge onto the image the update was meant to replace.
      #
      # The ReadOnly column is what tells the two apart, measured on a Pi 4:
      # records the store provides report true, records a `podman tag` created
      # report false.
      resolve() {
        podman images --format '{{.Repository}}:{{.Tag}}|{{.Id}}|{{.ReadOnly}}' 2>/dev/null \
          | awk -F'|' -v want="$1" '$1 == want && $3 == "true" { print $2; exit }'
      }

      store_id=$(resolve "$desired")
      if [ -z "$store_id" ]; then
        echo "the running generation names $desired, which this card's store does not carry" >&2
        echo "leaving current alone so the container can still start" >&2
        exit 1
      fi

      # Anything writable holding that name at a different id is a leftover whose
      # layers belong to a store that is no longer mounted. It would shadow the
      # store's copy for every consumer, not just this one, so it goes.
      podman images --format '{{.Repository}}:{{.Tag}}|{{.Id}}|{{.ReadOnly}}' 2>/dev/null \
        | awk -F'|' -v want="$desired" -v keep="$store_id" \
            '$1 == want && $3 == "false" && $2 != keep { print $2 }' \
        | while read -r stale; do
            echo "dropping stale writable record $stale holding the name of $desired" >&2
            podman image rm --force "$stale" > /dev/null 2>&1 || true
          done

      podman tag "$store_id" ${current} > /dev/null

      # Confirms the pointer resolves to something that can actually start. The
      # check matters because a tag can point at a record whose layers are gone,
      # and because the container unit refuses to pull (--pull=never), so a
      # broken pointer would stop BlueOS rather than quietly fetch a replacement.
      if ! timeout 60 podman run --rm --pull=never --log-driver=none --entrypoint /bin/sh ${current} \
        -c "test -s ${coreSentinel}" > /dev/null 2>&1; then
        echo "${current} does not run after pointing it at $desired" >&2
        stale=$(podman image inspect -f '{{.Id}}' ${current} 2>/dev/null || true)
        if [ -n "$stale" ] && [ "$stale" != "$store_id" ]; then
          podman image rm --force "$stale" > /dev/null 2>&1 || true
        fi
        podman tag "$store_id" ${current} > /dev/null || true
        exit 1
      fi
    '';
  };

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

    # Only converge when the generation changed. A manual
    # 'podman tag <new> current' has to survive reboots, and re-applying the
    # generation's image on every boot would silently undo it.
    running=$(readlink -f /run/current-system)
    if [ "$(cat ${appliedMarker} 2>/dev/null || true)" = "$running" ]; then
      exit 0
    fi

    # Exits non-zero when the image is not in the store, which a rollback treats
    # as a failed convergence but a boot does not: the previous image is still on
    # `current`, and starting it beats not starting BlueOS at all.
    if ! ${lib.getExe converge} "$desired"; then
      echo "${current} was left pointing at the previous image" >&2
      exit 0
    fi

    mkdir -p $(dirname ${appliedMarker})
    printf '%s\n' "$running" > ${appliedMarker}
  '';
  # Whether `current` names something other than the generation's image, and if so
  # arms the deadline for it. Runs before every container start, which is both
  # cheap and the right moment: the container about to start is what the deadline
  # judges.
  #
  # A name cannot tell a tag move from a reboot, so the comparison is by image id.
  # `judgedImage` is what stops a restart from re-arming: once an image has been
  # put under a deadline it has already been judged, and the next restart of a
  # container that is still under that deadline, or one that has since confirmed,
  # must not push the deadline out again. A rollback clears it, so deploying the
  # same image again after it was rejected is armed afresh.
  armIfMoved = pkgs.writeShellApplication {
    name = "blueos-core-arm-if-moved";
    runtimeInputs = [ podman pkgs.coreutils pkgs.gawk ];
    text = ''
      desired=$(sed -n 's/.*"container":"\([^"]*\)".*/\1/p' /etc/blueos/release.json)
      if [ -z "$desired" ]; then
        exit 0
      fi

      want=$(podman images --format '{{.Repository}}:{{.Tag}}|{{.Id}}|{{.ReadOnly}}' 2>/dev/null \
        | awk -F'|' -v want="$desired" '$1 == want && $3 == "true" { print $2; exit }')
      have=$(podman image inspect -f '{{.Id}}' ${current} 2>/dev/null || true)

      # Back on the generation's image, so nothing is outstanding. Dropping the
      # record here is what lets the same image be deployed and judged again
      # after it was reverted, which is the ordinary retry after a bad pull.
      if [ -n "$want" ] && [ "$want" = "$have" ]; then
        rm -f ${judgedImage}
        exit 0
      fi

      # A missing store copy means the converge step already reported it, and
      # arming would roll back to an image this card does not carry.
      if [ -z "$want" ] || [ -z "$have" ]; then
        exit 0
      fi

      if [ "$have" = "$(cat ${judgedImage} 2>/dev/null || true)" ]; then
        exit 0
      fi

      ${lib.getExe cfg.rollback.armImage} "$have"
      mkdir -p "$(dirname ${judgedImage})"
      printf '%s\n' "$have" > ${judgedImage}
    '';
  };

in
{
  imports = [
    ./options.nix
    ./host.nix
    # The generation records which image it runs, which is what the converge
    # step reads. Without this the guest has no release.json at all.
    ./version.nix
    # Same machinery as the native deployment: the generation is still the thing
    # an update moves, and a generation that boots but whose container never
    # comes up has to be given up on.
    ./rollback.nix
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

    # Importing rollback.nix gives the machinery; this turns it on. A guest card
    # needs it for the same reason a native one does: an update that boots but
    # whose BlueOS never answers has to be given up on, and that is the case the
    # bootloader cannot see.
    services.blueos.rollback.enable = mkDefault true;

    # The generation's own answer to "which image do I run". Defaulted from the
    # tag the card ships, so a build that says nothing still names something.
    services.blueos.container.containerImage = mkDefault pinned;

    # Restores what the running generation names, which is the same convergence
    # boot performs. A generation switch cannot do this: an image change leaves
    # the profile where it is, so there is nothing to move back, only the tag.
    #
    # Clearing the marker is what lets the rejected image be deployed again later;
    # without it the arming step would treat the retry as already judged.
    services.blueos.rollback.imageRollback = ''
      rm -f ${judgedImage}
      ${lib.getExe converge} "$(sed -n 's/.*"container":"\([^"]*\)".*/\1/p' /etc/blueos/release.json)"
      ${config.systemd.package}/bin/systemctl restart blueos-core.service
    '';

    # The target rollback.nix looks for. A unit listed here is what it judges, so
    # the container has to be in it: it is the only thing whose health says
    # whether an image change worked.
    systemd.targets.blueos = {
      description = "BlueOS";
      wantedBy = [ "multi-user.target" ];
    };

    # rpi/common.nix gives both deployments a bootcount U-Boot, and rollback.nix
    # is imported here too, so the counter has something to fall back to: it
    # writes the good.conf altbootcmd boots and clears /bootcount once a
    # generation confirms. Without that import the counter would climb until the
    # board stopped booting, which is why the two are wired together.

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
        # Required, not merely ordered: without the mount the images the card
        # carries are invisible, and everything downstream would either fail
        # obscurely or go looking for them in a registry.
        requires =
          [ "podman.service" ]
          ++ lib.optional (bakedStore != null) "blueos-podman-store.service";
        path = [
          podman
          # The script uses timeout, awk and sed to resolve names against the
          # store; with only podman on PATH they would not be found, and systemd
          # would report 203/EXEC rather than the missing tool.
          pkgs.coreutils
          pkgs.gawk
          pkgs.gnused
        ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          # Bounded even though loading archives is slow: an unbounded oneshot
          # can hang the boot with no way to see why. Fifteen minutes is well
          # past the worst measured load and still finite.
          TimeoutStartSec = lib.mkDefault "15min";
          # The container unit requires this one, so a failed pull would stop
          # BlueOS outright and Restart= on the container does not cover a
          # dependency failing. Retrying here is what the bootstrap's loop did:
          # a card that boots without a network or with a wrong clock (a Pi has
          # no RTC, and registry certificates validate by date) keeps trying.
          Restart = "on-failure";
          RestartSec = 10;
        };
        script = prepareScript;
      };

      # systemd owns the container, so Restart= replaces the supervisor the
      # bootstrap used to be. `--rm` creates it fresh from `current` on every
      # start, which is what makes a tag moved by hand take effect on restart
      # instead of being masked by a container created earlier.
      blueos-core = {
        description = "BlueOS core";
        # Also in blueos.target, which is what rollback.nix judges: the container
        # is the only unit in a guest whose health says whether the generation
        # works.
        wantedBy = [
          "multi-user.target"
          "blueos.target"
        ];
        after = [
          "podman.service"
          "blueos-core-prepare.service"
        ];
        # Wanted, not required: a failed or slow prepare would otherwise hold
        # the container's start job, and multi-user.target with it, for the
        # length of a pull. With --pull=never the container instead fails at
        # once when the image is not there yet and Restart= retries it, which is
        # how a card that boots before its network still comes up.
        wants = [ "blueos-core-prepare.service" ];
        requires = [ "podman.service" ];
        path = [
          podman
          pkgs.coreutils
          pkgs.gawk
        ];
        serviceConfig = {
          Type = "exec";
          Restart = "always";
          RestartSec = 5;
          TimeoutStartSec = 0;
          TimeoutStopSec = 60;
          # Before anything starts from `current`, record whether the tag was
          # moved away from the generation's image. That is the only place a
          # deploy is visible: it changes no generation, so the pre-switch check
          # never fires for it.
          ExecStartPre = "${lib.getExe armIfMoved}";
          ExecStart =
            "${podman}/bin/podman run --rm --name ${container} --network host --privileged --pull=never"
            + " --env ${lib.escapeShellArg "BLUEOS_ENVIRONMENT_FILE=${environmentInContainer}"}"
            + " --env ${lib.escapeShellArg "BLUEOS_DEPLOYMENT=container"}"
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
