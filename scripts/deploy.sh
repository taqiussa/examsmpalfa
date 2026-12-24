#!/usr/bin/env bash
# Deploy produksi dari laptop tanpa GitHub Actions.
# Usage: git pull --ff-only origin main && bash scripts/deploy.sh
# LAN sekolah: SSH_HOST=alfaoffline bash scripts/deploy.sh
set -Eeuo pipefail
umask 077

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

main() {
  [[ $# == 0 ]] || fail 'Usage: SSH_HOST=alfatail bash scripts/deploy.sh'
  cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
  local host="${SSH_HOST:-alfatail}"
  case "$host" in alfatail|alfaoffline) ;; *) fail 'SSH_HOST harus alfatail atau alfaoffline.' ;; esac
  local image='docker.io/taqiussa/smpalfa:exam'
  local helper='scripts/deploy-quadlet.sh'
  local service='smpalfa_exam'
  local start commit remote image_id digest ref
  for cmd in git podman ssh tar mktemp; do command -v "$cmd" >/dev/null || fail "$cmd belum tersedia."; done
  remote="$(git remote get-url origin)"
  case "$remote" in
    https://github.com/taqiussa/examsmpalfa|https://github.com/taqiussa/examsmpalfa.git|git@github.com:taqiussa/examsmpalfa|git@github.com:taqiussa/examsmpalfa.git|ssh://git@github.com/taqiussa/examsmpalfa|ssh://git@github.com/taqiussa/examsmpalfa.git) ;;
    *) fail 'Remote origin bukan repo produksi yang ditentukan.' ;;
  esac
  [[ "$(git symbolic-ref --short -q HEAD)" == main ]] || fail 'Checkout branch main dahulu.'
  [[ -z "$(git status --porcelain --untracked-files=all)" ]] || fail 'Working tree tidak bersih; commit atau simpan perubahan dahulu.'
  start="$(git rev-parse HEAD)"
  git pull --ff-only origin main
  commit="$(git rev-parse HEAD)"
  [[ "$commit" == "$(git rev-parse origin/main)" ]] || fail 'HEAD tidak sama dengan origin/main.'
  [[ -z "$(git status --porcelain --untracked-files=all)" ]] || fail 'Working tree tidak bersih sesudah pull.'
  # Jika helper ini ikut berubah saat pull, jangan jalankan versi lama.
  if ! git diff --quiet "$start" "$commit" -- scripts/deploy.sh; then
    exec bash scripts/deploy.sh
  fi
  # Snapshot hanya file yang tercatat pada commit; file lokal/ignored tidak dikirim ke build.
  deploy_tmp="$(mktemp -d)"
  trap 'rm -rf -- "$deploy_tmp"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  mkdir "$deploy_tmp/source"
  git archive --format=tar "$commit" | tar -xf - -C "$deploy_tmp/source"
  [[ -f "$deploy_tmp/source/$helper" ]] || fail 'Helper deploy server tidak ditemukan.'
  if [[ -z "${REGISTRY_AUTH_FILE:-}" && -f "$HOME/.config/containers/auth.json" ]]; then
    export REGISTRY_AUTH_FILE="$HOME/.config/containers/auth.json"
  fi
  printf 'Build %s dari commit %s\n' "$image" "$commit"
  podman build --platform linux/amd64 --iidfile "$deploy_tmp/image-id" -f "$deploy_tmp/source/Dockerfile" -t "$image" "$deploy_tmp/source"
  image_id="$(cat "$deploy_tmp/image-id")"
  [[ "$image_id" =~ ^(sha256:)?[0-9a-f]{64}$ ]] || fail 'ID image lokal tidak valid.'
  podman push --digestfile "$deploy_tmp/digest" "$image_id" "docker://$image"
  digest="$(cat "$deploy_tmp/digest")"
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || fail 'Digest registry tidak valid.'
  ref="${image%:*}@$digest"
  printf 'Deploy %s ke %s via %s\n' "$ref" "$service" "$host"
  ssh -o BatchMode=yes -o StrictHostKeyChecking=yes -o ConnectTimeout=15 "$host" bash -s -- "$ref" "$service" < "$deploy_tmp/source/$helper"
}

main "$@"
