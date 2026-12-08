#!/usr/bin/env bash
# Answers one question, before any of the guest redesign is worth building:
#
#   Can an image served from the read-only squashfs store be re-pointed at
#   runtime with `podman tag`, and still run afterwards?
#
# The whole "generation carries the image, `current` is the live pointer" design
# depends on the answer being yes. nix/packages/blueos-podman-store/synth-store.sh
# claims a tag of a read-only-store image is copied into the writable store,
# "which has none of them: the image lists but cannot run". If that is true the
# design has to change, so this measures it instead of assuming either way.
#
# Everything is written to the FAT partition, so a card pulled out of the Pi can
# be read on any computer. Run it twice with a reboot in between: the second run
# is what proves the pointer survives, which is what a rollback relies on.

# writeShellApplication wraps this in `set -o errexit`, which is the opposite of
# what a probe wants: a failing step is a finding to report, not a reason to
# stop. `-u` is kept, because a typo'd variable should still be loud.
set -u
set +e
set +o pipefail

REPORT=/boot/firmware/RETAG-PROBE.txt
# Appended across boots, so a card pulled after the second run carries both
# results rather than only the most recent one.
HISTORY=/boot/firmware/RETAG-PROBE-HISTORY.txt
STATE_DIR=/var/lib/blueos-retag-probe
BOOT_MARKER=$STATE_DIR/boots

# The command that proves an image's *layers* resolved, not merely that its
# record exists. These are the same entrypoints guest.nix uses as sentinels.
CORE_SENTINEL=/usr/bin/start-blueos-core
BOOTSTRAP_SENTINEL=/main.py

mkdir -p "$STATE_DIR"

boots=$(cat "$BOOT_MARKER" 2>/dev/null || echo 0)
boots=$((boots + 1))
printf '%s\n' "$boots" > "$BOOT_MARKER"

# Rewritten every boot, so the file always describes the run that just happened.
: > "$REPORT"

say() { printf '%s\n' "$*" >> "$REPORT"; }
blank() { say ""; }

section() {
    blank
    say "### $*"
}

# Captures a command's exit status and output without letting either abort the
# probe, because a failing step here is a result rather than an error.
attempt() {
    local label=$1
    shift
    local output status
    output=$("$@" 2>&1)
    status=$?
    section "$label"
    say "command: $*"
    say "exit: $status"
    if [ -n "$output" ]; then
        printf '%s\n' "$output" >> "$REPORT"
    fi
    return $status
}

# Whether <ref> can actually start: its layers have to resolve for the sentinel
# read inside it to succeed. That is the test the design hinges on.
runs() {
    local ref=$1 sentinel=$2
    podman run --rm --log-driver=none --entrypoint /bin/sh "$ref" -c "test -s '$sentinel'" > /dev/null 2>&1
}

refs() {
    podman images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null || true
}

# Excludes `current` itself: after the first run it points at a core image and
# would otherwise be picked as the source, so the second run would compare the
# pointer against itself and report nothing useful.
first_ref() {
    refs | grep -v -- ':current$' | grep -m1 -- "$1" || true
}

image_id() {
    podman image inspect -f '{{.Id}}' "$1" 2>/dev/null || echo ""
}

say "BlueOS retag probe"
say "boot number: $boots"
say "date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
say "kernel: $(uname -r)"
say "architecture: $(uname -m)"

# The report is only useful if it is on a partition a computer can read. The
# firmware mount is `nofail`, so a card whose FAT partition did not mount would
# otherwise take this file on the ext4 root and hide it. Comparing device
# numbers is what answers that: a separate device means a separate, mountable
# filesystem, whatever it turns out to be. The journal copy at the end is the
# fallback, and this line says when that is what to use.
firmware_device=$(stat -c %d /boot/firmware 2>/dev/null || echo none)
root_device=$(stat -c %d / 2>/dev/null || echo different)
if [ "$firmware_device" != "$root_device" ]; then
    say "report partition: its own filesystem, readable by pulling the card"
else
    say "report partition: NOT mounted separately - /boot/firmware is on the root"
    say "                  filesystem, so this file is not visible by pulling the"
    say "                  card. Read it with:"
    say "                  journalctl -u blueos-retag-probe -b"
fi

if [ "$boots" -gt 1 ]; then
    say ""
    say "This is at least the second run, so the 'current' lines below answer"
    say "whether the pointer survived a reboot."
fi

# --- preconditions -----------------------------------------------------------

section "image store"
say "mountpoint /run/blueos-store: $(mountpoint /run/blueos-store > /dev/null 2>&1 && echo yes || echo no)"
if [ -r /etc/containers/storage.rootful.conf.d/10-nixos-rootful.conf ]; then
    say "additionalimagestores line:"
    grep -i additionalimagestores /etc/containers/storage.rootful.conf.d/10-nixos-rootful.conf >> "$REPORT" 2>&1 || true
fi

attempt "podman version" podman --version
attempt "podman images as seen by this host" podman images --format '{{.Repository}}:{{.Tag}} id={{.Id}} r/o={{.ReadOnly}}'

core_ref=$(first_ref blueos-core)
bootstrap_ref=$(first_ref blueos-bootstrap)

section "images chosen for the test"
say "core:      ${core_ref:-<none found>}"
say "bootstrap: ${bootstrap_ref:-<none found>}"

if [ -z "$core_ref" ]; then
    blank
    say "VERDICT: INCONCLUSIVE"
    say "No blueos-core image is visible, so there is nothing to re-point."
    say "Check that the store is mounted and that 'podman images' lists it."
    exit 0
fi

# Recorded before anything moves, so the "did it survive" answer is honest.
section "pointer as found at the start of this boot"
say "current id: $(image_id docker.io/bluerobotics/blueos-core:current)"
say "current names: $(podman image inspect -f '{{.Names}}' docker.io/bluerobotics/blueos-core:current 2>/dev/null || echo '<absent>')"

# The cross-boot half of the test. Boot 1 records what `current` was left
# pointing at; every later boot compares against that recording, which is the
# only way to tell whether the pointer is durable state or a per-boot artifact.
expected_file=$STATE_DIR/expected-current-id
expected=$(cat "$expected_file" 2>/dev/null || echo "")
found=$(image_id docker.io/bluerobotics/blueos-core:current)

survival=unknown
if [ -z "$expected" ]; then
    say ""
    say "no recording from an earlier boot, so survival is untested this run"
elif [ "$found" = "$expected" ]; then
    survival=ok
    say ""
    say "PASS: 'current' still resolves to the image recorded last boot ($expected)"
    if runs docker.io/bluerobotics/blueos-core:current "$CORE_SENTINEL"; then
        say "PASS: and it still runs after a reboot"
    else
        survival=failed
        say "FAIL: the pointer survived but the image no longer runs after a reboot"
    fi
else
    survival=failed
    say ""
    say "FAIL: 'current' was $expected last boot and is now ${found:-<absent>}"
    say "      The pointer did not survive the reboot."
fi

core_id=$(image_id "$core_ref")

# --- the experiment ----------------------------------------------------------

blank
say "=== baseline: does the shipped image run at all? ==="
if runs "$core_ref" "$CORE_SENTINEL"; then
    baseline=ok
    say "PASS: $core_ref starts and its layers resolve"
else
    baseline=failed
    say "FAIL: $core_ref does not run even before any tagging, so the store"
    say "      itself is suspect and the rest of this probe does not apply"
fi

blank
say "=== step 1: point 'current' at the core image ==="
attempt "podman tag core -> current" podman tag "$core_ref" docker.io/bluerobotics/blueos-core:current
say "current id after tagging: $(image_id docker.io/bluerobotics/blueos-core:current)"
say "current resolves to the core image: $([ "$(image_id docker.io/bluerobotics/blueos-core:current)" = "$core_id" ] && echo yes || echo no)"

if runs docker.io/bluerobotics/blueos-core:current "$CORE_SENTINEL"; then
    step1=ok
    say "PASS: running from 'current' works"
else
    step1=failed
    say "FAIL: 'current' lists but does not run"
fi

step2=skipped
if [ -n "$bootstrap_ref" ]; then
    blank
    say "=== step 2: move 'current' to a different image, as a rollback would ==="
    attempt "podman tag bootstrap -> current" podman tag "$bootstrap_ref" docker.io/bluerobotics/blueos-core:current
    bootstrap_id=$(image_id "$bootstrap_ref")
    say "current now resolves to the bootstrap image: $([ "$(image_id docker.io/bluerobotics/blueos-core:current)" = "$bootstrap_id" ] && echo yes || echo no)"

    if runs docker.io/bluerobotics/blueos-core:current "$BOOTSTRAP_SENTINEL"; then
        step2=ok
        say "PASS: 'current' followed the move and the new image runs"
    else
        step2=failed
        say "FAIL: 'current' did not follow the move, or the moved pointer does not run"
    fi

    blank
    say "=== step 3: move 'current' back, as a rollback back to good would ==="
    attempt "podman tag core -> current (again)" podman tag "$core_ref" docker.io/bluerobotics/blueos-core:current
    if runs docker.io/bluerobotics/blueos-core:current "$CORE_SENTINEL"; then
        step3=ok
        say "PASS: 'current' moved back and runs"
    else
        step3=failed
        say "FAIL: 'current' did not move back cleanly"
    fi
else
    step3=skipped
fi

blank
say "=== step 4: does the store stay consistent? ==="
attempt "podman system check --quick" podman system check --quick
attempt "images after the experiment" podman images --format '{{.Repository}}:{{.Tag}} id={{.Id}} r/o={{.ReadOnly}}'

section "where the pointer landed"
say "read-only store mount: $(mountpoint /run/blueos-store > /dev/null 2>&1 && echo mounted || echo not-mounted)"
say "writable store size: $(du -sB1 /var/lib/containers/storage 2>/dev/null | cut -f1) bytes"
say "writable overlay dirs:"
find /var/lib/containers/storage/overlay -maxdepth 2 -name diff -printf '  %p: %s bytes\n' 2>/dev/null >> "$REPORT" || true
say "images.json in writable store: $([ -f /var/lib/containers/storage/overlay-images/images.json ] && echo present || echo absent)"

# --- verdict -----------------------------------------------------------------

blank
say "=============================================================="
if [ "$baseline" = ok ] && [ "$step1" = ok ] \
    && { { [ "$step2" = ok ] && [ "$step3" = ok ]; } || [ "$step2" = skipped ]; } \
    && [ "$survival" != failed ]; then
    say "VERDICT: PASS"
    say "A read-only-store image can be re-pointed with 'podman tag' and still"
    say "runs. The plan's 'current' pointer design is viable as written."
    if [ "$survival" = unknown ]; then
        say ""
        say "The pointer's survival across a reboot is still untested: rebooting"
        say "a second time reports it, and that is what a rollback relies on."
    fi
else
    say "VERDICT: FAIL"
    if [ "$survival" = failed ]; then
        say "The pointer did not survive a reboot, or stopped working after one."
        say "A rollback that moves it would not be honoured on the next boot."
    else
        say "Tagging a read-only-store image does not produce something runnable."
    fi
    say ""
    say "The plan needs the fallback instead: write the chosen image id to a"
    say "file per activation and run the container by id, so nothing is tagged"
    say "at runtime. That keeps rollback working but drops 'current' as a"
    say "name users can move by hand."
fi
say "=============================================================="

# Records what the next boot should find, which is what makes the survival
# check meaningful. Written last so it describes the end state of this run.
image_id docker.io/bluerobotics/blueos-core:current > "$expected_file"

# The report lives on the FAT partition, which is readable from any computer
# without mounting the ext4 root. A copy goes to the journal too, for a card
# that is reachable over SSH.
sync
cat "$REPORT" >> "$HISTORY" 2>/dev/null || true
cat "$REPORT" > /dev/kmsg 2>/dev/null || true
sync
exit 0
