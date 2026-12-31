#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

echo "== Stopping both VMs =="
./scripts/stop-vms.sh

KEY="keys/ctfbuilder_ed25519"
GUEST="ctfbuilder@127.0.0.1"

# Per-host disposable-strip-boot SSH port (dev SSH port + 100; chosen
# so it can never collide with either host's own dev SSH_PORT --
# frontdesk=2204, backoffice=2205 -- from boot-vms.sh, including if
# both hosts' dev VMs are ever brought back up while a strip boot from
# this loop is still running).
declare -A STRIP_PORT=( [frontdesk]=2304 [backoffice]=2305 )

for HOST in frontdesk backoffice; do
  DISK="$HOST/disks/$HOST.qcow2"
  SEED="$HOST/seed/seed.img"
  OUT_DIR="$HOST/dist"
  OUT_IMAGE="$OUT_DIR/$HOST-two-offices-ctf.qcow2"
  if [ ! -f "$DISK" ]; then echo "Missing $DISK. Build the VMs first." >&2; exit 1; fi
  echo "== [$HOST] Snapshotting this verified, ready-to-play state =="
  qemu-img snapshot -d clean-start "$DISK" 2>/dev/null || true
  qemu-img snapshot -c clean-start "$DISK"
  mkdir -p "$OUT_DIR"
  echo "== [$HOST] Flattening =="
  rm -f "$OUT_IMAGE"
  qemu-img convert -l clean-start -O qcow2 -c "$DISK" "$OUT_IMAGE"

  echo "== [$HOST] Revoking the ctfbuilder build/provisioning account on the export copy =="
  # ctfbuilder (NOPASSWD sudo, key-based) is only ever needed by the
  # remote-provision-*.sh scripts during the build -- shipping it live
  # on the exported artifact would hand root to anyone who ever
  # obtains the matching private key, which (by shared template
  # convenience) is the exact same key across every box and host in
  # this whole series. Stripped here against a disposable boot of
  # OUT_IMAGE specifically (not the dev disk $DISK above) so a later
  # organizer can keep using remote-provision-*.sh against the live
  # dev VMs for further work on this box without needing to re-create
  # the account from scratch.
  PORT="${STRIP_PORT[$HOST]}"
  STRIP_PIDFILE="$OUT_DIR/.strip-vm.pid"
  ACCEL="tcg"
  [ -r /dev/kvm ] && [ -w /dev/kvm ] && ACCEL="kvm"
  qemu-system-x86_64 \
    -name "${HOST}-strip-export" \
    -machine type=q35,accel=$ACCEL \
    -cpu max -m 1024 -smp 2 \
    -drive file="$OUT_IMAGE",if=virtio,format=qcow2 \
    -drive file="$SEED",if=virtio,format=raw \
    -netdev passt,id=net0,path=/usr/bin/passt,tcp-ports=$PORT:22 \
    -device virtio-net-pci,netdev=net0 \
    -display none -serial file:"$OUT_DIR/.strip-vm-console.log" \
    -pidfile "$STRIP_PIDFILE" -daemonize
  STRIP_PID=$(cat "$STRIP_PIDFILE")

  STRIP_SSH_OPTS=(-i "$KEY" -p "$PORT" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5)
  abort_strip() {
    echo "$1" >&2
    kill "$STRIP_PID" 2>/dev/null || true
    rm -f "$STRIP_PIDFILE" "$OUT_DIR/.strip-vm-console.log"
    exit 1
  }
  for i in $(seq 1 60); do
    ssh "${STRIP_SSH_OPTS[@]}" "$GUEST" 'echo ok' >/dev/null 2>&1 && break
    sleep 5
    [ "$i" -eq 60 ] && abort_strip "[$HOST] Export-copy VM never came up over SSH."
  done

  # Can't userdel ctfbuilder outright -- it's the account running this
  # very SSH session, and the kernel refuses to remove a user with a
  # live process (confirmed: "userdel: user ctfbuilder is currently
  # used by process N", exit code 8, first time this ran on box 02).
  # Revoke what actually matters instead: the sudoers rule first,
  # verified gone from a fresh connection with no cached sudo ticket,
  # then the SSH key itself as the last action over this connection.
  ssh "${STRIP_SSH_OPTS[@]}" "$GUEST" 'sudo rm -f /etc/sudoers.d/90-cloud-init-users' \
    || abort_strip "[$HOST] Failed to remove ctfbuilder's sudoers rule on the export copy."
  if ssh "${STRIP_SSH_OPTS[@]}" "$GUEST" 'sudo -n true' 2>/dev/null; then
    abort_strip "[$HOST] ctfbuilder still has working sudo after revocation -- aborting export."
  fi
  # Remove the SSH key and sync in the SAME connection: a new ssh call
  # after authorized_keys is gone can never authenticate to run that
  # sync. And sync itself still matters here -- ext4 doesn't journal a
  # metadata change (an rm) to the virtual disk the instant the
  # syscall returns (confirmed the hard way on box 02: without this
  # sync, an independent fresh reboot of the "fixed" export showed
  # ctfbuilder's key working again). sync is unprivileged (flushing is
  # a syscall, not a permission), so no sudo needed, which matters
  # since sudo is already gone by now.
  ssh "${STRIP_SSH_OPTS[@]}" "$GUEST" 'rm -f /home/ctfbuilder/.ssh/authorized_keys; sync' \
    || abort_strip "[$HOST] Failed to remove ctfbuilder's authorized_keys (or sync) on the export copy."
  echo "[$HOST] Confirmed: ctfbuilder's sudo rights and SSH key are both gone on the export copy."

  # Stop this disposable VM the same (SIGTERM, not a guest-cooperative
  # poweroff -- ctfbuilder has no way left to run one) way
  # stop-vms.sh already stops the real dev VMs before every export.
  # QEMU unlinks its own -pidfile on exit, so check liveness by PID
  # (captured above), not by re-reading a file that may already be
  # gone.
  kill "$STRIP_PID" 2>/dev/null || true
  for i in $(seq 1 20); do
    kill -0 "$STRIP_PID" 2>/dev/null || break
    sleep 1
    [ "$i" -eq 20 ] && kill -9 "$STRIP_PID" 2>/dev/null
  done
  rm -f "$STRIP_PIDFILE" "$OUT_DIR/.strip-vm-console.log"

  echo "== [$HOST] Checksumming (after the account strip above, so this covers what actually ships) =="
  (cd "$OUT_DIR" && sha256sum "$(basename "$OUT_IMAGE")" > SHA256SUMS)
done

echo "== Restarting both VMs =="
./scripts/boot-vms.sh
echo "Done. Next: ./scripts/export-ovas.sh"
ls -lh frontdesk/dist backoffice/dist
