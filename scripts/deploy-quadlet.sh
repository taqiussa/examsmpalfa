#!/usr/bin/env bash
# Run as taqius on almusyaffa, with the reviewed workflow supplying fixed service names.
set -Eeuo pipefail
umask 077

fail() { printf '%s\n' "$*" >&2; exit 1; }
[[ $# -ge 2 ]] || fail 'Usage: deploy-quadlet.sh registry/repo:tag[@sha256:digest] service...'
[[ $(id -un) == taqius ]] || fail 'Run as the Quadlet owner taqius, not root.'
image="$1"; shift
[[ "$image" =~ ^[a-z0-9.-]+(/[a-z0-9._-]+)+(:[a-zA-Z0-9_.-]+)?(@sha256:[a-f0-9]{64})?$ && ( "$image" == *@sha256:* || "${image##*/}" == *:* ) ]] ||
  fail 'Image must be a fully qualified tagged or digest-pinned reference.'
# containers/image's Docker transport does not accept a tag AND digest.
# Keep the published tag in Actions; the host pull and Quadlet use the canonical digest.
if [[ "$image" == *@sha256:* ]]; then
  repository="${image%@*}"
  if [[ "${repository##*/}" == *:* ]]; then
    repository="${repository%:*}"
  fi
  image="$repository@${image##*@}"
fi

export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}"
[[ -S "$XDG_RUNTIME_DIR/bus" ]] || fail 'The taqius systemd user bus is unavailable.'
exec 9>"$XDG_RUNTIME_DIR/github-quadlet-deploy.lock"
flock -w 180 9 || fail 'Another Quadlet deployment is still running.'
dir="$(realpath -- "${XDG_CONFIG_HOME:-$HOME/.config}/containers/systemd")"
tmp="$(mktemp -d "$XDG_RUNTIME_DIR/github-quadlet-deploy.XXXXXX")"
declare -a names=() paths=() old_ids=() changed=()
declare -A seen=()

replace_image() {
  python3 - "$@" <<'PY'
import os, re, stat, sys, tempfile
from pathlib import Path
path, source, image = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
lines = source.read_text().splitlines(keepends=True)
section, indexes = '', []
for index, line in enumerate(lines):
    stripped = line.strip()
    if stripped.startswith('[') and stripped.endswith(']'):
        section = stripped
    if section == '[Container]' and re.match(r'^\s*Image\s*=', line):
        indexes.append(index)
if len(indexes) != 1:
    raise SystemExit(f'Expected exactly one Image= in {path.name}')
lines[indexes[0]] = f'Image={image}\n'
with tempfile.NamedTemporaryFile('w', dir=path.parent, prefix='.', delete=False) as output:
    staging = output.name
    output.writelines(lines)
try:
    os.chmod(staging, stat.S_IMODE(path.stat().st_mode))
    os.replace(staging, path)
finally:
    if os.path.exists(staging):
        os.unlink(staging)
PY
}

wait_ready() {
  local service="$1" want="${2#sha256:}" value got state health j
  for ((j=0; j<45; j++)); do
    if value=$(podman container inspect --format '{{.Image}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$service" 2>/dev/null); then
      read -r got state health <<<"$value"
      if [[ "${got#sha256:}" == "$want" && "$state" == running ]]; then
        case "$health" in
          healthy) return 0 ;;
          ''|'<no value>')
            sleep 2
            value=$(podman container inspect --format '{{.Image}} {{.State.Status}}' "$service" 2>/dev/null) || continue
            read -r got state <<<"$value"
            [[ "${got#sha256:}" == "$want" && "$state" == running ]] && return 0
            ;;
        esac
      fi
    fi
    sleep 2
  done
  printf 'Container %s did not reach running/healthy on the requested image.\n' "$service" >&2
  return 1
}

cleanup() {
  local rc=$? i restored=()
  trap - EXIT
  if (( rc != 0 && ${#changed[@]} > 0 )); then
    printf '%s\n' 'Deployment failed; restoring previous local image IDs. Database schema is not rolled back.' >&2
    for i in "${changed[@]}"; do
      if replace_image "${paths[i]}" "$tmp/$i.container" "${old_ids[i]}"; then
        restored+=("$i")
      else
        printf 'Could not restore Quadlet definition for %s.\n' "${names[i]}" >&2
      fi
    done
    if systemctl --user daemon-reload; then
      for i in "${restored[@]}"; do
        if systemctl --user restart "taqius-quadlet-${names[i]}.service" &&
          wait_ready "${names[i]}" "${old_ids[i]}"; then
          printf 'Previous image running: %s\n' "${names[i]}" >&2
        else
          printf 'Recovery failed for %s; manual attention required.\n' "${names[i]}" >&2
        fi
      done
    fi
  fi
  rm -rf -- "$tmp"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Resolve all targets and preserve their existing running image before any update.
for name in "$@"; do
  [[ "$name" =~ ^[a-z0-9][a-z0-9_-]*$ && -z "${seen[$name]:-}" ]] || fail "Invalid or duplicate service: $name"
  seen[$name]=1
  unit="taqius-quadlet-$name.service"
  path="$(systemctl --user show "$unit" -p SourcePath --value)"
  [[ -n "$path" && -f "$path" ]] || fail "No Quadlet source for $unit"
  path="$(realpath -- "$path")"
  [[ "$path" == "$dir/"*.container && -w "$path" ]] || fail "Unexpected Quadlet source for $unit"
  grep -Fxq "ContainerName=$name" "$path" || fail "Quadlet source does not declare $name"
  old="$(podman container inspect --format '{{.Image}}' "$name")"
  [[ "$old" =~ ^(sha256:)?[a-f0-9]{64}$ ]] || fail "Cannot preserve previous image for $name"
  [[ "$old" == sha256:* ]] || old="sha256:$old"
  i="${#names[@]}"
  cp -p -- "$path" "$tmp/$i.container"
  names+=("$name"); paths+=("$path"); old_ids+=("$old")
done

# Pull once while the current version is still serving. No registry secrets are printed.
# Stale Docker Hub credentials can fail pulls even for public images.
if ! podman pull "$image" >/dev/null 2>"$tmp/pull-error.log"; then
  if [[ "$image" == docker.io/taqiussa/* ]] &&
    grep -Eqi "invalid username/password|unauthorized|authentication required|access denied" "$tmp/pull-error.log"; then
    printf '%s\n' 'Docker Hub login was rejected; retrying this image with anonymous read access.' >&2
    printf '{"auths":{}}\n' >"$tmp/public-auth.json"
    podman pull --authfile "$tmp/public-auth.json" "$image" >/dev/null
  else
    cat "$tmp/pull-error.log" >&2
    exit 1
  fi
fi
new="$(podman image inspect --format '{{.Id}}' "$image")"
[[ "$new" =~ ^(sha256:)?[a-f0-9]{64}$ ]] || fail 'Cannot resolve the pulled image ID.'

for i in "${!names[@]}"; do
  replace_image "${paths[i]}" "$tmp/$i.container" "$image"
  changed+=("$i")
done
systemctl --user daemon-reload
for i in "${!names[@]}"; do
  name="${names[i]}"
  systemctl --user restart "taqius-quadlet-$name.service"
  wait_ready "$name" "$new"
  printf 'Deployed and running: %s (%s)\n' "$name" "$image"
done
