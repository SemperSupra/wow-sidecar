#!/usr/bin/env bash
# Run only in the explicitly scoped public hosted candidate job.
set -Eeuo pipefail

arch="${1:-amd64}"
layout="$RUNNER_TEMP/wow-sidecar-oci-layout"
scratch="$(mktemp -d "$RUNNER_TEMP/wow-oci-quadlet.XXXXXXXX")"
service=wow-public-oci-qualification.service
container=wow-public-oci-qualification
image=localhost/wow-oci-quadlet:qualification
node=public-oci-quadlet
unit="$HOME/.config/containers/systemd/wow-public-oci-qualification.container"
state="$scratch/state"
endpoint=http://127.0.0.1:18081

test "$GITHUB_ACTIONS" = true
test "$RUNNER_OS" = Linux
case "$arch:$RUNNER_ARCH:$(uname -m)" in
  amd64:X64:x86_64|arm64:ARM64:aarch64) ;;
  *) exit 2 ;;
esac
test "$(id -u)" -ne 0
test ! -e "$unit"

cleanup() {
  systemctl --user stop "$service" >/dev/null 2>&1 || true
  rm -f -- "$unit"
  systemctl --user daemon-reload >/dev/null 2>&1 || true
  podman rm -f "$container" >/dev/null 2>&1 || true
}
trap cleanup EXIT
trap 'systemctl --user status "$service" --no-pager >&2 || true; podman logs --tail=20 "$container" >&2 || true' ERR

sudo apt-get update -qq
sudo apt-get install -y -qq podman uidmap slirp4netns fuse-overlayfs
sudo loginctl enable-linger "$(id -un)"
sudo systemctl start "user@$(id -u).service"
export XDG_RUNTIME_DIR="/run/user/$(id -u)"
export DBUS_SESSION_BUS_ADDRESS="unix:path=$XDG_RUNTIME_DIR/bus"
test -S "$XDG_RUNTIME_DIR/bus"
podman --version
test "$(podman info --format '{{.Host.Security.Rootless}}')" = true

# Flatten only the OCI index. Keep the platform manifest and its blobs unchanged.
flat="$scratch/$arch"
mkdir "$flat"
cp -r "$layout/blobs" "$flat/"
cp "$layout/oci-layout" "$flat/"
python3 - "$layout" "$flat" "$arch" > "$scratch/oci-digests" <<'PY'
import hashlib
import json
import re
import sys
from pathlib import Path

root, flat = map(Path, sys.argv[1:3])
arch = sys.argv[3]

def verified_blob(descriptor):
    digest = descriptor["digest"]
    assert re.fullmatch(r"sha256:[0-9a-f]{64}", digest)
    raw = (root / "blobs" / "sha256" / digest.split(":")[1]).read_bytes()
    assert len(raw) == descriptor["size"]
    assert hashlib.sha256(raw).hexdigest() == digest.split(":")[1]
    return raw

def platform_descriptors(index):
    for descriptor in index["manifests"]:
        if descriptor.get("mediaType") == "application/vnd.oci.image.index.v1+json":
            yield from platform_descriptors(json.loads(verified_blob(descriptor)))
        else:
            platform = descriptor.get("platform", {})
            if platform.get("os") == "linux" and platform.get("architecture") == arch:
                yield descriptor

(selected,) = platform_descriptors(json.loads((root / "index.json").read_text()))
manifest = json.loads(verified_blob(selected))
for descriptor in [manifest["config"], *manifest["layers"]]:
    verified_blob(descriptor)
(flat / "index.json").write_text(json.dumps({"schemaVersion": 2, "manifests": [selected]}) + "\n")
print(selected["digest"], manifest["config"]["digest"])
PY
read -r manifest_digest config_digest < "$scratch/oci-digests"
tar -cf "$scratch/$arch.oci" -C "$flat" index.json oci-layout blobs
imported="$(podman pull --quiet "oci-archive:$scratch/$arch.oci")"
test "${imported#sha256:}" = "${config_digest#sha256:}"
podman tag "$imported" "$image"
test "$(podman image inspect "$image" --format '{{.Config.User}}')" = '10001:10001'
test "$(podman image inspect "$image" --format '{{index .Labels "org.opencontainers.image.revision"}}')" = "$CANDIDATE_SHA"

install -d -m 0700 "$(dirname "$unit")" "$state"
podman unshare chown 10001:10001 "$state"
cat > "$unit" <<QUADLET
[Container]
Image=$image
Pull=never
ContainerName=$container
ReadOnly=true
User=10001:10001
PublishPort=127.0.0.1:18081:8080
Volume=$state:/var/lib/wow-sidecar
Environment=WOW_NODE_ID=$node
Environment=WOW_LOCALITY=cloud
Environment=WOW_LISTEN_ADDR=0.0.0.0:8080
[Service]
Restart=no
TimeoutStartSec=45
QUADLET

ready() {
  local generation="$1"
  local health
  for _ in $(seq 1 30); do
    if health="$(curl --fail --silent --max-time 2 "$endpoint/healthz")" &&
      jq -e --arg sha "$CANDIDATE_SHA" --arg version "$BUILD_VERSION" --arg node "$node" \
        --argjson generation "$generation" \
        '.status == "ok" and .source_revision == $sha and .build_version == $version and .node_id == $node and .generation == $generation' \
        <<<"$health" >/dev/null; then
      curl --fail --silent --max-time 2 "$endpoint/readyz" |
        jq -e --arg node "$node" --argjson generation "$generation" \
          '.status == "ready" and .node_id == $node and .generation == $generation' >/dev/null
      jq -er '.incarnation_id | select(type == "string" and length > 0)' <<<"$health"
      return
    fi
    sleep 1
  done
  return 1
}

systemctl --user daemon-reload
systemctl --user start "$service"
initial="$(ready 1)"
podman cp "$container:/wow-sidecar" "$scratch/wow-sidecar"
binary_sha="$(sha256sum "$scratch/wow-sidecar" | cut -d' ' -f1)"
if [[ "$arch" == arm64 ]]; then
  test "$binary_sha" = "$EXPECTED_BINARY_SHA256"
else
  cmp "build/go-container/$arch/wow-sidecar" "$scratch/wow-sidecar"
fi
systemctl --user restart "$service"
restarted="$(ready 2)"
test "$initial" != "$restarted"
systemctl --user stop "$service"
cleanup
test ! -e "$unit"
test "$(podman ps -a --filter "name=^$container$" --format '{{.Names}}')" = ""
trap - EXIT

printf 'quadlet_runtime=PASS\nplatform=linux/%s\nsource_revision=%s\nmanifest_digest=%s\nconfig_digest=%s\nbinary_sha256=%s\ngenerations=1,2\n' \
  "$arch" "$CANDIDATE_SHA" "$manifest_digest" "$config_digest" "$binary_sha"
