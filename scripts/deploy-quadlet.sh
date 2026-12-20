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
declare -a names=() units=() paths=() old_ids=() changed=()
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
        if systemctl --user restart "${units[i]}" &&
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

# Resolve the systemd unit without changing the Podman container name.
resolve_quadlet() {
  local name="$1" missing_ok="${2:-no}" unit path
  local -a candidates=() sources=()
  for unit in "$name.service" "taqius-quadlet-$name.service"; do
    path="$(systemctl --user show "$unit" -p SourcePath --value 2>/dev/null)" || continue
    [[ -n "$path" ]] || continue
    [[ -f "$path" && ! -L "$path" ]] || fail "Invalid Quadlet source for $unit"
    path="$(realpath -- "$path")"
    [[ "$path" == "$dir/"* && "${path##*/}" == "${unit%.service}.container" && -w "$path" ]] ||
      fail "Unexpected Quadlet source for $unit"
    grep -Fxq "ContainerName=$name" "$path" || fail "Quadlet source does not declare $name"
    candidates+=("$unit")
    sources+=("$path")
  done
  if (( ${#candidates[@]} == 0 )) && [[ "$missing_ok" == yes ]]; then
    return 0
  fi
  (( ${#candidates[@]} == 1 )) || fail "Expected one Quadlet unit for $name, found ${#candidates[@]}"
  printf '%s\n%s\n' "${candidates[0]}" "${sources[0]}"
}

check_standby_definition() {
  local name="$1" resolved dormant rc
  resolved="$(resolve_quadlet "$name" yes)"
  [[ -z "$resolved" ]] || return 0
  if podman container exists "$name"; then
    fail "Unmanaged standby container exists: $name"
  else
    rc=$?
    [[ "$rc" == 1 ]] || fail "Cannot check standby container: $name"
  fi
  dormant="$(find "$dir" \( -name "$name.container" -o -name "taqius-quadlet-$name.container" \) -print -quit)"
  [[ -z "$dormant" ]] || fail "Unloaded standby Quadlet exists: $name"
}

# Resolve all targets and preserve their existing running image before any update.
for name in "$@"; do
  [[ "$name" =~ ^[a-z0-9][a-z0-9_-]*$ && -z "${seen[$name]:-}" ]] || fail "Invalid or duplicate service: $name"
  seen[$name]=1
  resolved="$(resolve_quadlet "$name")"
  unit="${resolved%%$'\n'*}"
  path="${resolved#*$'\n'}"
  check_standby_definition "${name}_green"
  old="$(podman container inspect --format '{{.Image}}' "$name")"
  [[ "$old" =~ ^(sha256:)?[a-f0-9]{64}$ ]] || fail "Cannot preserve previous image for $name"
  [[ "$old" == sha256:* ]] || old="sha256:$old"
  i="${#names[@]}"
  cp -p -- "$path" "$tmp/$i.container"
  names+=("$name"); units+=("$unit"); paths+=("$path"); old_ids+=("$old")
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

# Sourced by the SSH deployment stream. Legacy script holds the shared host lock.
blue_green_release() {
  python3 - "$@" <<'QUADLET_BLUE_GREEN_PY'
import json
import os
import re
import subprocess
import signal
import sys
import tempfile
import time
from pathlib import Path

def require(value, message):
    if not value:
        raise RuntimeError(message)
    return value

def command(*args, check=True):
    return subprocess.run(args, text=True, capture_output=True, check=check, timeout=140)

def inspect(name):
    return json.loads(command("podman", "inspect", name).stdout)[0]

def resolve_quadlet(name, missing_ok=False):
    root=(Path(os.environ.get("XDG_CONFIG_HOME") or (Path.home()/".config"))/"containers/systemd").resolve(strict=True)
    candidates=[]
    for unit in (name+".service", "taqius-quadlet-"+name+".service"):
        raw=command("systemctl","--user","show",unit,"-p","SourcePath","--value",check=False).stdout.strip()
        if not raw:
            continue
        path=Path(raw)
        require(path.is_file() and not path.is_symlink(), f"{name}: invalid Quadlet source for {unit}")
        path=path.resolve(strict=True)
        require(path.is_relative_to(root) and path.name==unit.removesuffix(".service")+".container"
                and os.access(path,os.W_OK), f"{name}: unexpected Quadlet source for {unit}")
        require(f"ContainerName={name}" in path.read_text().splitlines(), f"{name}: Quadlet has unexpected ContainerName")
        candidates.append((unit,path))
    if not candidates and missing_ok:
        return None
    require(len(candidates)==1, f"{name}: expected one Quadlet unit, found {len(candidates)}")
    return candidates[0]

def target_quadlet(base, target, canonical_unit, canonical, existing):
    if target==base:
        return canonical_unit,canonical
    resolved=resolve_quadlet(target,missing_ok=True)
    if resolved:
        return resolved
    require(existing is None, f"{target}: unmanaged standby container exists")
    root=(Path(os.environ.get("XDG_CONFIG_HOME") or (Path.home()/".config"))/"containers/systemd").resolve(strict=True)
    for basename in (target+".container", "taqius-quadlet-"+target+".container"):
        require(not any(root.rglob(basename)), f"{target}: unloaded standby Quadlet exists")
    prefix="taqius-quadlet-" if canonical_unit.startswith("taqius-quadlet-") else ""
    return prefix+target+".service", canonical.parent/(prefix+target+".container")

def status(name):
    p=command("podman","container","inspect",name,check=False)
    return json.loads(p.stdout)[0] if p.returncode == 0 else None

def aliases(base, mounted, active_cfg):
    networks=mounted["NetworkSettings"]["Networks"]
    require(len(networks)==1, f"{base}: unsupported network count")
    net, data=next(iter(networks.items()))
    require(re.fullmatch(r"[A-Za-z0-9_.-]+",net), "unexpected network name")
    names={base, *(data.get("Aliases") or []), *(data.get("DNSNames") or [])}
    for match in re.finditer(r"(?m)^Network=.*",active_cfg):
        names.update(re.findall(r"(?:[:,])alias=([A-Za-z0-9_.-]+)",match[0]))
    green=base+"_green"
    names.discard(green)
    return net, names

def gateway_file(mounts):
    p=[Path(m["Source"]) for m in mounts if m.get("Destination")=="/etc/nginx/conf.d/default.conf"]
    require(len(p)==1 and p[0].is_file() and not p[0].is_symlink() and os.access(p[0],os.W_OK),
            "Nginx gateway writable mounted file not found")
    return p[0]

def direct_files(mounts):
    for m in mounts:
        destination=m.get("Destination")
        if destination in ("/etc/traefik","/etc/traefik/dynamic"):
            root=Path(m["Source"])/"dynamic" if destination=="/etc/traefik" else Path(m["Source"])
            if root.is_dir():
                yield from sorted(p for p in root.iterdir() if p.suffix in (".yml",".yaml",".toml") and p.is_file())

ROUTE=re.compile(r"(?m)^[ \t]*server \{[^\n]*?server_name[ \t]+([^;]+);[^\n]*?set \$[a-zA-Z0-9_]+ http://([a-zA-Z0-9_.-]+):(\d+);")
DIRECT=re.compile(r"""(?m)^[ \t]*(?:-[ \t]*)?url\s*[:=]\s*["']?https?://([A-Za-z0-9_.-]+):\d+""")
BLOCK=re.compile(r"(?ms)^\[Container\][ \t]*\n(.*?)(?=^\[|\Z)")

def plan(base, conf, tfiles):
    canonical_unit,canonical=resolve_quadlet(base)
    template=canonical.read_text()
    base_meta=status(base)
    require(base_meta, f"{base}: canonical slot must still exist (needed by existing hooks)")
    net,names=aliases(base,base_meta,template)
    green=base+"_green"
    allnames=names|{green}
    for path, body in tfiles:
        if any(m[1] in allnames for m in DIRECT.finditer(body)):
            raise RuntimeError(f"{base}: direct Traefik route in {path.name}; requires explicit mapping, not switched")
    found=[m for m in ROUTE.finditer(conf) if m[2] in allnames]
    require(len(found)==1, f"{base}: expected one exact Nginx target, found {len(found)}")
    hit=found[0]
    hosts=hit[1].split()
    require(hosts and all(re.fullmatch(r"[A-Za-z0-9.-]+",h) for h in hosts), f"{base}: unsupported host rule")
    active=green if hit[2]==green else base
    target=base if active==green else green
    live=status(active)
    require(live and live["State"]["Status"]=="running", f"{base}: routed slot is not running")
    existing=status(target)
    target_unit,target_path=target_quadlet(base,target,canonical_unit,canonical,existing)
    return dict(base=base, unit=target_unit, target_path=target_path, template=template,
                net=net, host=hosts[0], port=hit[3], active=active,target=target,
                existing=existing, span=hit.span(2))

def candidate_config(item, image):
    template=item["template"]
    m=require(BLOCK.search(template), "missing [Container]")
    body=m[1]
    require(not re.search(r"(?m)^\s*PublishPort\s*=|--network-alias|--publish|--ip(?:4|6)?\b",body),
            f'{item["base"]}: host/special networking requires manual policy')
    remove=r"Image|Pull|AutoUpdate"
    additions=[f"Image={image}","Pull=never"]
    if item["base"]=="sdalfa_berkahaulia":
        additions += ["Environment=APP_DEBUG=false", "Environment=SESSION_SECURE_COOKIE=true"]
    # The canonical slot keeps its existing network aliases; the new slot must not claim them.
    if item["target"]!=item["base"]:
        remove+=r"|ContainerName|HostName|IP|IP6|MACAddress|Network"
        additions += [f'ContainerName={item["target"]}',f'Network={item["net"]}']
    body=re.sub(rf"(?m)^[ \t]*(?:{remove})[ \t]*=.*\n?", "",body)
    body=re.sub(r"(?m)^[ \t]*Environment\s*=\s*(?:AUTORUN_ENABLED|AUTORUN_LARAVEL_MIGRATION|AUTORUN_LARAVEL_MIGRATION_FORCE|AUTORUN_LARAVEL_SCHEDULE|SCHEDULER_ENABLED)=[^\n]*\n?","",body)
    additions += ["Environment=AUTORUN_ENABLED=false","Environment=AUTORUN_LARAVEL_MIGRATION=false",
                  "Environment=AUTORUN_LARAVEL_MIGRATION_FORCE=false",
                  "Environment=AUTORUN_LARAVEL_SCHEDULE=false","Environment=SCHEDULER_ENABLED=false"]
    return template[:m.start(1)]+body.rstrip()+"\n"+"\n".join(additions)+"\n\n"+template[m.end(1):]

def atomic(path, content, mode):
    fd,t=tempfile.mkstemp(dir=path.parent,prefix=".bluegreen-",suffix=".tmp")
    try:
        with os.fdopen(fd,"wb") as fp:
            fp.write(content)
            fp.flush()
            os.fsync(fp.fileno())
        os.chmod(t,mode)
        os.replace(t,path)
    finally:
        Path(t).unlink(missing_ok=True)

def web(host, target, port, endpoint, content=None):
    opts=["podman","exec","rl-gateway","wget","-q","-T","4","-O","-","--header","Host: "+host,
          f"http://{target}:{port}{endpoint}"]
    p=command(*opts,check=False)
    return p.returncode==0 and (content is None or all(s in p.stdout for s in content))

def ready(item,digest):
    name=item["target"]
    markers=("Memuat formulir masuk","rewrite/assets/") if item["base"]=="web_ppaq" else None
    endpoints=("/login",) if markers else ("/health","/up","/login","/")
    due=time.monotonic()+75
    while time.monotonic()<due:
        meta=status(name)
        if meta and meta.get("Image","").removeprefix("sha256:")==digest and meta["State"]["Status"]=="running":
            health=(meta["State"].get("Health") or {}).get("Status","")
            if health not in ("starting","unhealthy"):
                for endpoint in endpoints:
                    if web(item["host"], name, item["port"], endpoint, markers):
                        return endpoint
        time.sleep(2)
    raise RuntimeError(f"{name}: candidate digest/health check failed")

def laravel_gate(item):
    name=item["target"]
    has=command("podman","exec",name,"test","-f","/var/www/html/artisan",check=False)
    if has.returncode==1:
        return  # Non-Laravel artifact.
    require(has.returncode==0, f"{name}: unable to identify Laravel runtime")
    p=command("podman","exec","--workdir","/var/www/html",name,"php","artisan","migrate:status",
              "--no-interaction","--no-ansi",check=False)
    require(p.returncode==0 and not re.search(r"\bPending\b",p.stdout), f"{name}: migration pending or schema check failed; use reviewed migration before release")
    php=r"""require "vendor/autoload.php";
$app=require "bootstrap/app.php";
$app->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();
echo json_encode([config("session.driver"),config("session.files"),config("app.key") !== null]);"""
    p=command("podman","exec","--workdir","/var/www/html",name,"php","-r",php,check=False)
    require(p.returncode==0, f"{name}: could not validate Laravel session configuration")
    driver, path, key=json.loads(p.stdout)
    require(key and driver in ("database","redis","memcached","dynamodb","cookie","file"), f"{name}: session configuration not shareable")
    if driver=="file":
        require(path and any(path==m["Destination"] or path.startswith(m["Destination"].rstrip("/")+"/")
                        for m in inspect(name).get("Mounts",[]) if m.get("Type") in ("bind","volume")
                        and m.get("Destination") not in ("","/")),
                f"{name}: file sessions do not use a shared mount")

def reload_gateway():
    command("podman","exec","rl-gateway","nginx","-t")
    command("podman","exec","rl-gateway","nginx","-s","reload")

def mounted_write(path, data):
    # Do not replace inode: Nginx is bind-mounted to this exact host file.
    with path.open("r+b") as fp:
        fp.write(data)
        fp.truncate()
        fp.flush()
        os.fsync(fp.fileno())

def run(image,digest,bases):
    require(re.fullmatch(r".+@sha256:[0-9a-f]{64}",image), "image must be pinned to a digest")
    digest=digest.removeprefix("sha256:")
    require(re.fullmatch(r"[0-9a-f]{64}",digest), "unexpected image ID")
    require(bases and len(set(bases))==len(bases) and all(re.fullmatch(r"[a-z0-9][a-z0-9_]+",n) for n in bases), "invalid release target list")
    gateway=gateway_file(inspect("rl-gateway")["Mounts"])
    before=gateway.read_bytes()
    conf=before.decode()
    tfiles=[(p,p.read_text()) for p in set(direct_files(inspect("a_traefik")["Mounts"]))]
    items=[plan(base,conf,tfiles) for base in bases]
    require(len({x["span"] for x in items})==len(items), "conflicting route edits")
    root=Path.home()/".local/state/quadlet-blue-green"
    root.mkdir(parents=True,exist_ok=True,mode=0o700)
    previous={}
    for x in items:
        guard=root/(x["base"]+".json")
        if guard.exists():
            last=json.loads(guard.read_text())
            require(last.get("active")==x["active"], f'{x["base"]}: release state disagrees with Nginx')
            require(time.time()-last["switched_at"]>=300, f'{x["base"]}: previous slot still in five-minute drain window')
        previous[x["base"]]=guard
    state=Path(tempfile.mkdtemp(prefix="release-",dir=root))
    (state/"gateway.before").write_bytes(before)
    after=conf
    for x in sorted(items,key=lambda a:a["span"],reverse=True):
        lo,hi=x["span"]
        after=after[:lo]+x["target"]+after[hi:]
    after=after.encode()
    (state/"gateway.after").write_bytes(after)
    prepared=[]
    route_touched=False
    try:
        for x in items:
            q=x["target_path"]
            require(not q.is_symlink(), "unexpected Quadlet symlink")
            existed=q.exists()
            old=q.read_bytes() if existed else None
            mode=q.stat().st_mode & 0o777 if existed else 0o600
            if old is not None:
                (state/(x["target"]+".before.container")).write_bytes(old)
            candidate=candidate_config(x,image).encode()
            atomic(q,candidate,mode)
            prepared.append((x,q,old,mode))
        command("systemctl","--user","daemon-reload")
        for x,_,_,_ in prepared:
            command("systemctl","--user","restart",x["unit"])
            x["endpoint"]=ready(x,digest)
            laravel_gate(x)
        require(gateway.read_bytes()==before,"gateway changed concurrently; nothing routed")
        route_touched=True
        mounted_write(gateway,after)
        reload_gateway()
        for x in items:
            ok=False
            for _ in range(12):
                # Nginx routes by Host. This is an ingress probe, not a blind write retry.
                if web(x["host"],"127.0.0.1","8080",x["endpoint"]):
                    ok=True; break
                time.sleep(1)
            require(ok,f'{x["base"]}: routed health probe failed')
        for x in items:
            p=previous[x["base"]]
            atomic(p,json.dumps(dict(active=x["target"],previous=x["active"],switched_at=time.time(),backup=str(state))).encode(),0o600)
            print(f'BLUE_GREEN_ACTIVE={x["base"]}:{x["target"]} previous={x["active"]}',flush=True)
        print(f"Blue–Green rollout ready; old slots retained; backup: {state}",flush=True)
    except BaseException:
        can_restore=True
        if route_touched:
            try:
                mounted_write(gateway,before)
                reload_gateway()
            except Exception:
                can_restore=False
                print(f"Gateway rollback failed; leave both slots running and restore from {state}",file=sys.stderr)
        if can_restore:
            for x,q,old,mode in reversed(prepared):
                command("systemctl","--user","stop",x["unit"],check=False)
                if old is None: q.unlink(missing_ok=True)
                else: atomic(q,old,mode)
            command("systemctl","--user","daemon-reload",check=False)
            for x,_,old,_ in prepared:
                if old is not None and x["existing"] and x["existing"]["State"]["Status"]=="running":
                    command("systemctl","--user","start",x["unit"],check=False)
        raise

if __name__=="__main__":
    def interrupt(signum, frame):
        raise RuntimeError(f"interrupted by signal {signum}")
    signal.signal(signal.SIGTERM, interrupt)
    signal.signal(signal.SIGINT, interrupt)
    try:
        run(sys.argv[1],sys.argv[2],sys.argv[3:])
    except Exception as e:
        sys.exit(f"BLUE-GREEN STOP: {e}")
QUADLET_BLUE_GREEN_PY
}

blue_green_release "$image" "$new" "${names[@]}"
