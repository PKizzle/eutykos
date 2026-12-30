#!/usr/bin/env bash
# The chart's hostSystemd installer (deploy/helm/nydus-snapshotter/files/host-systemd.sh) against
# a real systemd: a privileged container runs systemd as PID 1 and plays the node. The installer
# runs inside it exactly as in the DaemonSet pod (nsenter into PID 1), with the unit, config and
# script rendered by `helm template` and the binaries taken from a snapshotter image.
#
#   H1  install: the unit is enabled and active, the files are in place
#   H2  a second install with nothing changed does not restart the unit (same InvocationID)
#   H3  a changed config restarts it, and a changed binary is swapped by rename (new inode)
#   H4  a restart marker left by an interrupted run restarts the unit on the next run
#   H5  a binary that does not run on the host is never swapped in
#   H6  the snapshotter runs with FDSTORE set; a build whose driver probe checks the fd store
#       (snapshotter/src/probe/mod.rs) reports it present
#   H7  the pod probes and `run` (journal follow) work against the host unit
#   H8  mounts served over fanotify and over FUSE return the image's data after a restart and a crash,
#       because the unit's descriptors come back from the fd store
#   H9  uninstall leaves no unit, files or process; a unit the chart did not install is left alone
#   H10 a node without systemd, with an old one or with a read-only target folder is refused with one
#       message and left unchanged; an old systemd does not stop the update of an installed unit
#
# Requirements: docker (privileged containers, cgroup v2 host), helm, yq (mikefarah), curl.
#   IMAGE=ghcr.io/pkizzle/nydus:v3.6.0 misc/helm/host-systemd-test.sh
# NODE_BASE=<image> is the node's distribution (apt or dnf), and so its systemd version.
# SNAPSHOTTER_BIN=<linux containerd-nydus> replaces the image's snapshotter binary, e.g. a local build.
set -euo pipefail

IMAGE=${IMAGE:-ghcr.io/pkizzle/nydus:v3.6.0}
CHART=${CHART:-$(cd "$(dirname "$0")/../.." && pwd)/deploy/helm/nydus-snapshotter}
NODE_BASE=${NODE_BASE:-debian:trixie-slim}
NODE_IMAGE=nydus-host-systemd-node:$(tr -c '[:alnum:]\n' - <<< "$NODE_BASE")
CONTAINERD_VERSION=${CONTAINERD_VERSION:-2.3.3}
RELEASE=${RELEASE:-${IMAGE##*:}} # its static binaries hold nydusify
case $(uname -m) in arm64 | aarch64) ARCH=arm64 ;; *) ARCH=amd64 ;; esac
NAME=nydus-host-systemd-$$
WORK=$(mktemp -d)
UNIT=nydus-snapshotter.service

FAILURES=0
step() { echo; echo "### $* ###"; }
pass() { echo "  ok: $*"; }
fail() { echo "  !! FAIL: $*"; FAILURES=$((FAILURES + 1)); }
lacks() { ! grep -q "$1" <<< "$2"; }
check() { local what=$1; shift; if "$@"; then pass "$what"; else fail "$what"; fi; }

node() { docker exec "$NAME" "$@"; }
installer() {
  docker exec -e SRC_BIN_DIR=/src/bin -e SRC_CONFIG=/src/config.toml \
    -e SRC_UNIT=/src/$UNIT "$NAME" sh /src/host-systemd.sh "$@"
}
invocation() { node systemctl show -p InvocationID --value $UNIT; }

cleanup() {
  docker rm -fv "$NAME" "$NAME-registry" > /dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

step "render the chart (deploymentMode=hostSystemd)"
render() {
  helm template t "$CHART" --set deploymentMode=hostSystemd \
    --set config.profile=containerd --set config.peerMirror.preset=none --set config.features.prefetch=false \
    --set-string config.extraToml=$'[backends.registry]\nplain_http = true' "$@" > "$WORK/chart.yaml"
}
render
cm() { yq ea "select(.kind == \"ConfigMap\" and .metadata.name == \"$1\") | .data[\"$2\"]" "$WORK/chart.yaml"; }
cm t-nydus-snapshotter-host-systemd host-systemd.sh > "$WORK/host-systemd.sh"
cm t-nydus-snapshotter-host-systemd $UNIT > "$WORK/$UNIT"
cm t-nydus-snapshotter-config config.toml > "$WORK/config.toml"
render --set-json 'config.fsDrivers=[{"type":"fusedev"}]'
cm t-nydus-snapshotter-config config.toml > "$WORK/fuse.toml"
for f in host-systemd.sh $UNIT config.toml fuse.toml; do [ -s "$WORK/$f" ] || { echo "empty $f"; exit 1; }; done

step "start a systemd node ($NODE_BASE)"
docker build -q -t "$NODE_IMAGE" --build-arg BASE="$NODE_BASE" - > /dev/null << 'EOF'
ARG BASE
FROM $BASE
RUN if command -v apt-get; then apt-get update && apt-get install -y --no-install-recommends systemd util-linux e2fsprogs ca-certificates; \
  else dnf install -y systemd util-linux e2fsprogs diffutils findutils; fi \
 && systemctl mask getty.target systemd-logind.service
STOPSIGNAL SIGRTMIN+3
CMD ["/lib/systemd/systemd"]
EOF
docker run -d --name "$NAME" --privileged --cgroupns=private \
  --tmpfs /run --tmpfs /run/lock "$NODE_IMAGE" > /dev/null
for _ in $(seq 60); do
  state=$(node systemctl is-system-running 2> /dev/null || true)
  case $state in running | degraded) break ;; esac
  sleep 1
done
echo "  systemd: $state, $(node systemctl --version | head -1)"
# The snapshotter root on ext4, which supports fanotify pre-content marks (overlayfs does not).
node sh -c 'truncate -s 1G /var/tmp/root.img && mkfs.ext4 -q /var/tmp/root.img &&
  mkdir -p /var/lib/containerd-nydus && mount -o loop /var/tmp/root.img /var/lib/containerd-nydus'
node mkdir -p /src/bin
for f in host-systemd.sh $UNIT config.toml fuse.toml; do docker cp "$WORK/$f" "$NAME:/src/$f"; done
cid=$(docker create "$IMAGE")
for b in containerd-nydus nydus-image; do docker cp "$cid:/usr/local/bin/$b" "$WORK/$b"; docker cp "$WORK/$b" "$NAME:/src/bin/$b"; done
docker rm "$cid" > /dev/null
if [ -n "${SNAPSHOTTER_BIN:-}" ]; then docker cp "$SNAPSHOTTER_BIN" "$NAME:/src/bin/containerd-nydus"; fi

step "H1 install"
installer install
check "unit active" test "$(node systemctl is-active $UNIT)" = active
check "unit enabled" test "$(node systemctl is-enabled $UNIT)" = enabled
for f in /usr/local/bin/containerd-nydus /usr/local/bin/nydus-image /etc/nydus/config.toml /etc/systemd/system/$UNIT; do
  check "$f installed" node test -f "$f"
done
check "no restart marker left" node test ! -e /run/containerd-nydus/host-systemd.restart-required

step "H2 unchanged second run"
before=$(invocation)
out=$(installer install)
printf '    %s\n' "$out"
check "InvocationID unchanged" test "$(invocation)" = "$before"
check "reported unchanged" grep -q "files unchanged" <<< "$out"

step "H3 changed config restarts, binary swapped by rename"
before=$(invocation)
node sh -c 'echo "# changed" >> /src/config.toml'
installer install > /dev/null
check "InvocationID changed after config change" test "$(invocation)" != "$before"
check "unit active after restart" test "$(node systemctl is-active $UNIT)" = active
before=$(invocation)
inode=$(node stat -c %i /usr/local/bin/nydus-image)
node sh -c 'printf "\n" >> /src/bin/nydus-image'
installer install > /dev/null
check "InvocationID changed after binary change" test "$(invocation)" != "$before"
check "binary replaced by rename (new inode)" test "$(node stat -c %i /usr/local/bin/nydus-image)" != "$inode"
check "host binary matches source" node cmp -s /src/bin/nydus-image /usr/local/bin/nydus-image

step "H4 restart marker from an interrupted run"
before=$(invocation)
node touch /run/containerd-nydus/host-systemd.restart-required
installer install > /dev/null
check "InvocationID changed" test "$(invocation)" != "$before"
check "marker removed" node test ! -e /run/containerd-nydus/host-systemd.restart-required

step "H5 a binary that does not run is not swapped in"
before=$(invocation)
node cp /src/bin/nydus-image /src/nydus-image.good
node sh -c 'printf "not an executable\n" > /src/bin/nydus-image'
if installer install > /dev/null 2>&1; then fail "install with a broken binary succeeded"; else pass "install failed"; fi
check "host binary still the good one" node cmp -s /src/nydus-image.good /usr/local/bin/nydus-image
check "unit not restarted" test "$(invocation)" = "$before"
node mv /src/nydus-image.good /src/bin/nydus-image
installer install > /dev/null
check "the next good run clears the marker" node test ! -e /run/containerd-nydus/host-systemd.restart-required

step "H6 fd store"
pid=$(node systemctl show -p MainPID --value $UNIT)
version=$(node systemctl --version | sed -n '1s/^systemd \([0-9]*\).*/\1/p')
if [ "$version" -ge 254 ]; then
  check "FDSTORE=512 in the snapshotter's environment" \
    node sh -c "tr '\0' '\n' < /proc/$pid/environ | grep -qx FDSTORE=512"
  check "unit FileDescriptorStorePreserve=restart" \
    test "$(node systemctl show -p FileDescriptorStorePreserve --value $UNIT)" = restart
else
  echo "  systemd $version sets no FDSTORE variable and ignores these keys of the unit:"
  node journalctl -o cat | grep "$UNIT.*Unknown" | sort -u | sed 's/^/    /'
fi
check "unit FileDescriptorStoreMax=512" test "$(node systemctl show -p FileDescriptorStoreMax --value $UNIT)" = 512
if node grep -q "fanotify can be selected" /src/bin/containerd-nydus; then
  journal=$(node journalctl "_SYSTEMD_INVOCATION_ID=$(invocation)" -o cat)
  if grep -q "fanotify .*failed\|fanotify.*unavailable" <<< "$journal" && ! grep -q "fd store" <<< "$journal"; then
    echo "  skip: fanotify failed an earlier probe on this kernel, so the fd store was not consulted"
  else
    check "driver probe reports the fd store present" grep -Eq "systemd fd store present|has FileDescriptorStoreMax=512" <<< "$journal"
    check "driver probe does not reject fanotify for a missing fd store" lacks "no systemd fd store" "$journal"
  fi
else
  echo "  skip: this snapshotter build does not check the fd store in its driver probe"
fi

step "H7 pod probes and journal follow"
for _ in $(seq 30); do installer probe ready > /dev/null 2>&1 && break; sleep 1; done
check "liveness probe" installer probe
check "readiness probe" installer probe ready
out=$(docker exec -e SRC_BIN_DIR=/src/bin -e SRC_CONFIG=/src/config.toml -e SRC_UNIT=/src/$UNIT \
  "$NAME" timeout 5 sh /src/host-systemd.sh run 2>&1 || true)
check "run shows the unit's journal" grep -q "driver probe result" <<< "$out"
# Like the pod, with a mount namespace of its own: exec probes join the one `run` is in.
# shellcheck disable=SC2016 # expands inside the node
check "run stays in the pod's mount namespace, where the probes find the script" \
  docker exec -e SRC_BIN_DIR=/src/bin -e SRC_CONFIG=/src/config.toml -e SRC_UNIT=/src/$UNIT "$NAME" sh -c '
    unshare -m sh /src/host-systemd.sh run > /tmp/run.log 2>&1 & pid=$!
    timeout 30 sh -c "until grep -q \"driver probe result\" /tmp/run.log; do sleep 1; done" &&
      [ "$(readlink /proc/$pid/ns/mnt)" != "$(readlink /proc/1/ns/mnt)" ]
    rc=$?; kill $pid; exit $rc'
node systemctl stop $UNIT
if installer probe > /dev/null 2>&1; then fail "liveness passed with the unit stopped"; else pass "liveness fails with the unit stopped"; fi
installer install > /dev/null
check "install starts a stopped unit" test "$(node systemctl is-active $UNIT)" = active

step "H8 live mounts"
docker run -d --name "$NAME-registry" --network "container:$NAME" registry:2 > /dev/null
curl -fsSL --retry 5 "https://github.com/containerd/containerd/releases/download/v$CONTAINERD_VERSION/containerd-static-$CONTAINERD_VERSION-linux-$ARCH.tar.gz" | tar xz -C "$WORK"
curl -fsSL --retry 5 "https://github.com/${GITHUB_REPOSITORY:-PKizzle/eutykos}/releases/download/$RELEASE/nydus-static-$RELEASE-linux-$ARCH.tgz" | tar xz -C "$WORK"
for b in bin/containerd bin/ctr nydus-static/nydusify; do docker cp -q "$WORK/$b" "$NAME:/src/bin/"; done
# containerd's state on ext4: overlayfs does not stack on the node's own overlayfs.
node sh -c 'mkdir -p /var/lib/containerd-nydus/containerd /var/lib/containerd &&
  mount --bind /var/lib/containerd-nydus/containerd /var/lib/containerd'
cat > "$WORK/containerd.toml" << 'TOML'
version = 3
[proxy_plugins.nydus]
  type = "snapshot"
  address = "/run/containerd-nydus/containerd-nydus-grpc.sock"
  [proxy_plugins.nydus.exports]
    enable_remote_snapshot_annotations = "true"
[[plugins.'io.containerd.transfer.v1.local'.unpack_config]]
  platform = "linux"
  snapshotter = "overlayfs"
  differ = "walking"
[[plugins.'io.containerd.transfer.v1.local'.unpack_config]]
  platform = "linux"
  snapshotter = "nydus"
  differ = "walking"
TOML
docker cp -q "$WORK/containerd.toml" "$NAME:/src/containerd.toml"
node systemd-run --quiet --unit=containerd --property=Type=notify /src/bin/containerd --config /src/containerd.toml
stored() { node systemctl show -p NFileDescriptorStore --value $UNIT; }
ready() { node timeout 60 sh -c "until /src/bin/containerd-nydus healthcheck --ready --socket=/run/containerd-nydus/containerd-nydus-api.sock; do sleep 1; done"; }
sums() { node sh -c "cd $1 && find . -type f | sort | xargs -d '\n' sha256sum"; }
# live <mount type> <alpine tag>: libcrypto is opened before the restart and first read after it.
live() {
  local plain=localhost:5000/alpine:$2 converted=localhost:5000/alpine:$2-nydus dir=/mnt/$1 want got before lib
  node mkdir -p "$dir/plain" "$dir/nydus"
  node /src/bin/nydusify copy --source "docker.io/library/alpine:$2" --target "$plain" --target-plain-http 2>&1 | tail -n 1
  node /src/bin/nydusify convert --source "$plain" --target "$converted" --plain-http \
    --nydus-image /src/bin/nydus-image --work-dir /tmp/convert 2>&1 | tail -n 1
  node /src/bin/ctr images pull --plain-http "$plain" > /dev/null
  node /src/bin/ctr images pull --plain-http --snapshotter nydus "$converted" > /dev/null
  node /src/bin/ctr images mount "$plain" "$dir/plain" > /dev/null
  node /src/bin/ctr images mount --snapshotter nydus "$converted" "$dir/nydus" > /dev/null
  check "$1: the image is served over $1" grep -q " $1" <<< "$(node grep containerd-nydus /proc/mounts)"
  want=$(sums "$dir/plain")
  lib=$(node sh -c "cd $dir/plain && find . -name libcrypto.so.3 -type f")
  before=$(stored)
  echo "    $before stored descriptors, cache $(node du -sk /var/lib/containerd-nydus/cache | cut -f1) KiB"
  check "$1: descriptors are stored" test "$before" -gt 0
  got=$(node sh -c "exec 3< $dir/nydus/$lib && systemctl restart $UNIT && sha256sum <&3 | cut -c1-64")
  check "$1: a file opened before the restart reads right after it" grep -q "^$got  $lib$" <<< "$want"
  check "$1: ready after the restart" ready
  check "$1: the same number of descriptors is stored" test "$(stored)" = "$before"
  pid=$(node systemctl show -p MainPID --value $UNIT)
  node systemctl kill --signal=KILL --kill-who=main $UNIT
  sleep 2
  check "$1: systemd started it again" test "$(node systemctl show -p MainPID --value $UNIT)" != "$pid"
  check "$1: ready after a crash" ready
  check "$1: the same number of descriptors is stored" test "$(stored)" = "$before"
  check "$1: every file reads right after both" test "$(sums "$dir/nydus")" = "$want"
  node umount "$dir/plain" "$dir/nydus"
}
node cp /src/config.toml /src/fanotify.toml
node cp /src/fuse.toml /src/config.toml
installer install > /dev/null
live fuse 3.20
node cp /src/fanotify.toml /src/config.toml
installer install > /dev/null
if grep -qi "selected filesystem driver.*fanotify" <<< "$(node journalctl "_SYSTEMD_INVOCATION_ID=$(invocation)" -o cat)"; then
  live erofs 3.21
else
  echo "  skip: fanotify is not available on this kernel"
fi
node systemctl stop containerd

step "H9 uninstall"
pid=$(node systemctl show -p MainPID --value $UNIT)
installer uninstall
check "snapshotter process $pid gone" node test ! -e "/proc/$pid"
check "unit unknown to systemd" test "$(node systemctl show -p LoadState --value $UNIT)" = not-found
for f in /usr/local/bin/containerd-nydus /usr/local/bin/nydus-image /etc/nydus /etc/systemd/system/$UNIT \
  /etc/systemd/system/multi-user.target.wants/$UNIT; do
  check "$f removed" node test ! -e "$f"
done
check "uninstall again is a no-op" installer uninstall
node sh -c "printf '[Service]\nExecStart=/bin/sleep infinity\n' > /etc/systemd/system/$UNIT"
installer uninstall > /dev/null
check "a unit the chart did not install is left alone" node test -f /etc/systemd/system/$UNIT
if installer install > /dev/null 2>&1; then fail "install replaced a foreign unit"; else pass "install refuses a foreign unit"; fi
node rm "/etc/systemd/system/$UNIT"

step "H10 unsuitable nodes"
# refused <what the node lacks>: the install fails with one line that names it and the way out.
refused() {
  local out
  if out=$(installer install 2>&1); then fail "install without $1 succeeded"; return; fi
  printf '    %s\n' "$out"
  check "names '$1'" grep -qF "it lacks $1." <<< "$out"
  check "names deploymentMode=pod" grep -q "deploymentMode=pod" <<< "$out"
  check "says so in one line" test "$(wc -l <<< "$out")" -eq 1
  check "installed nothing" node sh -c "! ls /etc/systemd/system/$UNIT /etc/nydus /usr/local/bin/nydus-image 2> /dev/null"
}
old_systemd() { # comes before the real systemctl in PATH
  # shellcheck disable=SC2016 # the node's shell expands it
  node sh -c 'printf "%s\n" "#!/bin/sh" "[ \"\$1\" != --version ] || { echo \"systemd 238 (238)\"; exit; }" \
    "exec /usr/bin/systemctl \"\$@\"" > /usr/local/sbin/systemctl && chmod +x /usr/local/sbin/systemctl'
}
node mount --bind /usr/local/bin /usr/local/bin
node mount -o remount,bind,ro /usr/local/bin
refused "write access to /usr/local/bin"
node umount /usr/local/bin
node mv /run/systemd/system /run/systemd/system.hidden
refused "systemd as its init system"
node mv /run/systemd/system.hidden /run/systemd/system
old_systemd
refused "systemd 239 or newer (it has 238)"
node rm /usr/local/sbin/systemctl
installer install > /dev/null
old_systemd
check "an installed unit is still updated" installer install

echo
if [ "$FAILURES" -gt 0 ]; then echo "FAILED: $FAILURES check(s)"; exit 1; fi
echo "PASSED"
