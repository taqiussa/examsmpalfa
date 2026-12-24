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

ROUTE_SPECS=[["smpalfa_exam","rl-rust-examsmpalfa",["exam.smpalmusyaffa.sch.id"],"websecure",3000]]

def route_file(mounts):
    direct=[Path(m["Source"]) for m in mounts if m.get("Destination")=="/etc/traefik/dynamic"]
    parents=[Path(m["Source"])/"dynamic" for m in mounts if m.get("Destination")=="/etc/traefik"]
    root=direct or parents
    require(len(root)==1 and root[0].is_dir(), "unique mounted Traefik dynamic directory required")
    path=root[0]/"apps.yml"
    require(path.is_file() and not path.is_symlink() and os.access(path,os.W_OK), "writable apps.yml is required")
    return path

def parse_route_config(text):
    import yaml
    class UniqueLoader(yaml.SafeLoader):
        pass
    def mapping(loader,node):
        pairs=loader.construct_pairs(node)
        result={}
        for key,value in pairs:
            require(key not in result, f"duplicate YAML key: {key}")
            result[key]=value
        return result
    UniqueLoader.add_constructor("tag:yaml.org,2002:map",mapping)
    cfg=yaml.load(text,Loader=UniqueLoader)
    require(isinstance(cfg,dict) and isinstance(cfg.get("http"),dict),"expected Traefik http configuration")
    return cfg

def direct_plan(base,conf,names):
    cfg=parse_route_config(conf)["http"]
    expected=[spec for spec in ROUTE_SPECS if spec[0]==base]
    require(expected,f"{base}: no explicit Traefik route mapping")
    routers,services=cfg["routers"],cfg["services"]
    routes=[]
    for _,router,hosts,ep,port in expected:
        r=routers.get(router,{})
        require(r.get("service")==router and r.get("entryPoints")==[ep],f"{router}: unexpected service/entrypoint")
        rule=r.get("rule","")
        terms=[t.strip() for t in rule.split("||")]
        actual=[re.fullmatch(r"Host\(\x60([A-Za-z0-9.-]+)\x60\)",t) for t in terms]
        require(all(actual) and sorted(m[1] for m in actual)==sorted(hosts),f"{router}: unexpected host rule")
        lb=services.get(router,{}).get("loadBalancer",{})
        servers=lb.get("servers",[])
        require(len(servers)==1 and isinstance(servers[0],dict),f"{router}: expected one backend")
        url=servers[0].get("url")
        allowed={f"http://{slot}:{port}" for slot in (base,base+"_green")}
        require(url in allowed and lb.get("passHostHeader",True) is True,f"{router}: backend not an exact managed slot")
        routes.append(dict(router=router,hosts=hosts,entrypoint=ep,port=port,old_url=url))
    # Refuse to deploy if another apps.yml service refers to this application/alias
    # outside the reviewed mapping, even if it is not currently linked by a router.
    reviewed={route["router"] for route in routes}
    for svc,val in services.items():
        for server in val.get("loadBalancer",{}).get("servers",[]):
            m=re.fullmatch(r"https?://([A-Za-z0-9_.-]+):[0-9]+",server.get("url",""))
            if m and m[1] in (names|{base,base+"_green"}):
                require(svc in reviewed,f"{base}: unexpected backend service {svc}")
    active={r["old_url"].split("://",1)[1].rsplit(":",1)[0] for r in routes}
    ports={r["port"] for r in routes}
    require(len(active)==1 and len(ports)==1,f"{base}: public/private/LAN routes disagree")
    # Local apps retain the LAN hostname for direct readiness probes.
    preferred=next((r for r in routes if r["entrypoint"]=="lan"),routes[0])
    return next(iter(active)),str(next(iter(ports))),preferred["hosts"],routes

def route_candidate(conf,items):
    import yaml
    cfg=parse_route_config(conf)
    changed=set()
    for item in items:
        for r in item["routes"]:
            router=r["router"]
            require(router not in changed,"overlapping Traefik service changes")
            changed.add(router)
            servers=cfg["http"]["services"][router]["loadBalancer"]["servers"]
            require(servers[0]["url"]==r["old_url"],f"{router}: backend changed while constructing candidate")
            servers[0]["url"]=f'http://{item["target"]}:{r["port"]}'
    candidate=yaml.safe_dump(cfg,sort_keys=False).encode()
    require(parse_route_config(candidate)==cfg,"candidate YAML changed semantics")
    return candidate

def origin_get(host,ep,path,marker=None):
    args=["curl","--noproxy","*","-ksS","--max-time","5"]
    args += ["-w","\n%{http_code}"] if marker else ["-o","/dev/null","-w","%{http_code}"]
    if ep=="websecure":
        args += ["--connect-to",f"{host}:443:127.0.0.1:28443",f"https://{host}{path}"]
    elif ep=="private":
        args += ["-H","Host: "+host,"http://127.0.0.1:28080"+path]
    elif ep=="lan":
        args += ["-H","Host: "+host,"http://192.168.102.11:8080"+path]
    else:
        raise RuntimeError(f"unknown entrypoint {ep}")
    p=command(*args,check=False)
    if marker:
        body,_,code=p.stdout.rpartition("\n")
        return int(code) if p.returncode==0 and code.isdigit() and marker in body else 0
    return int(p.stdout) if p.returncode==0 and p.stdout.isdigit() else 0

def prove_routes(items,old=False,health=False):
    import uuid
    remaining={}
    for x in items:
        for r in x["routes"]:
            for host in r["hosts"]:
                key=(host,r["router"]+"@file")
                url=r["old_url"] if old else f'http://{x["target"]}:{r["port"]}'
                require(key not in remaining,"duplicate route probe")
                remaining[key]=(x,r,url)
    due=time.monotonic()+60
    while remaining and time.monotonic()<due:
        pending={}
        for key,(x,r,url) in remaining.items():
            host,router=key
            # A unique, harmless GET path identifies this exact request in access logs.
            path="/__quadlet_route_probe_"+uuid.uuid4().hex
            code=origin_get(host,r["entrypoint"],path)
            if 200<=code<500 and code!=429:
                health_ok=True
                if health:
                    api=globals().get("API_BASE")
                    marker="Failed to Get Token, empty key" if api=="smpalfa_api" else None
                    actual=origin_get(host,r["entrypoint"],x["endpoint"],marker)
                    health_ok=(actual==405) if api=="smkalfa_api" else (200<=actual<400)
                if health_ok:
                    pending[path]=(key,url)
        if pending:
            logs=command("podman","logs","--since","90s","a_traefik",check=False)
            if logs.returncode==0:
                for line in (logs.stdout+"\n"+logs.stderr).splitlines():
                    try: row=json.loads(line)
                    except (ValueError,TypeError): continue
                    if not isinstance(row,dict): continue
                    path=row.get("RequestPath")
                    if path not in pending: continue
                    key,url=pending[path]
                    if (row.get("RequestHost"),row.get("RouterName"))==key and str(row.get("ServiceURL","")).rstrip("/")==url:
                        remaining.pop(key,None)
        if remaining: time.sleep(1)
    require(not remaining,"Traefik effective route proof failed: "+str(sorted(remaining)))

def wait_drained(item):
    # No fixed five-minute delay. A running standby must have no remaining
    # inbound TCP connections on its application port before it can be restarted.
    name=item["target"]
    due=time.monotonic()+60
    quiet=0
    while time.monotonic()<due:
        meta=status(name)
        if not meta or meta["State"]["Status"]!="running":
            return
        pid=meta["State"].get("Pid")
        require(isinstance(pid,int) and pid>0,f"{name}: missing network namespace PID")
        lines=[]
        for family in ("tcp","tcp6"):
            path=Path(f"/proc/{pid}/net/{family}")
            try:
                text=path.read_text()
            except FileNotFoundError:
                if family=="tcp6": continue
                raise
            except PermissionError:
                result=command("podman","exec",name,"cat",f"/proc/net/{family}",check=False)
                require(result.returncode==0,f"{name}: cannot inspect {family} for drain")
                text=result.stdout
            lines.extend(text.splitlines()[1:])
        port=int(item["port"])
        busy=False
        for line in lines:
            fields=line.split()
            require(len(fields)>=4,"unexpected kernel socket table")
            # ESTABLISHED, SYN_SENT, SYN_RECV, CLOSE_WAIT, NEW_SYN_RECV.
            if int(fields[1].rsplit(":",1)[1],16)==port and fields[3] in ("01","02","03","08","0C"):
                busy=True
        quiet=0 if busy else quiet+1
        if quiet>=2: return
        time.sleep(1)
    raise RuntimeError(f"{name}: previous requests still active; no restart performed")

BLOCK=re.compile(r"(?ms)^\[Container\][ \t]*\n(.*?)(?=^\[|\Z)")

def plan(base, conf):
    canonical_unit,canonical=resolve_quadlet(base)
    template=canonical.read_text()
    base_meta=status(base)
    require(base_meta, f"{base}: canonical slot must still exist (needed by existing hooks)")
    net,names=aliases(base,base_meta,template)
    green=base+"_green"
    active,port,hosts,routes=direct_plan(base,conf,names)
    target=base if active==green else green
    live=status(active)
    require(live and live["State"]["Status"]=="running", f"{base}: routed slot is not running")
    existing=status(target)
    target_unit,target_path=target_quadlet(base,target,canonical_unit,canonical,existing)
    return dict(base=base, unit=target_unit, target_path=target_path, template=template,
                net=net, host=hosts[0], port=port, active=active,target=target,
                existing=existing, routes=routes)

def candidate_config(item, image):
    target_path=item["target_path"]
    target_exists=target_path.exists()
    template=target_path.read_text() if target_exists else item["template"]
    m=require(BLOCK.search(template), "missing [Container]")
    body=m[1]
    require(not re.search(r"(?m)^\s*PublishPort\s*=|--network-alias|--publish|--ip(?:4|6)?\b",body),
            f'{item["base"]}: host/special networking requires manual policy')
    remove=r"Image|Pull|AutoUpdate"
    additions=[f"Image={image}","Pull=never"]
    if item["base"]=="sdalfa_berkahaulia":
        additions += ["Environment=APP_DEBUG=false", "Environment=SESSION_SECURE_COOKIE=true"]
    # The canonical slot keeps its existing network aliases; the new slot must not claim them.
    if not target_exists and item["target"]!=item["base"]:
        remove+=r"|ContainerName|HostName|IP|IP6|MACAddress|Network"
        additions += [f'ContainerName={item["target"]}',f'Network={item["net"]}']
    body=re.sub(rf"(?m)^[ \t]*(?:{remove})[ \t]*=.*\n?", "",body)
    # Keep the existing slot’s production startup policy and environment sources.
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
    proto="http" if host.endswith((".lokal",".localhost")) else "https"
    p=command("podman","exec","a_traefik","wget","-S","-T","4","-O","-",
              "--header","Host: "+host,"--header","X-Forwarded-Proto: "+proto,
              f"http://{target}:{port}{endpoint}",check=False)
    status=re.search(r"HTTP/\d(?:\.\d)?\s+(\d{3})",p.stderr)
    first=int(status[1]) if status else 0
    return p.returncode==0 and 200<=first<300 and (content is None or all(s in p.stdout for s in content))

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


def run(image,digest,bases):
    require(re.fullmatch(r".+@sha256:[0-9a-f]{64}",image), "image must be pinned to a digest")
    digest=digest.removeprefix("sha256:")
    require(re.fullmatch(r"[0-9a-f]{64}",digest), "unexpected image ID")
    require(bases and len(set(bases))==len(bases) and all(re.fullmatch(r"[a-z0-9][a-z0-9_]+",n) for n in bases), "invalid release target list")
    route_path=route_file(inspect("a_traefik")["Mounts"])
    before=route_path.read_bytes()
    route_mode=route_path.stat().st_mode & 0o777
    conf=before.decode()
    items=[plan(base,conf) for base in bases]
    prove_routes(items,old=True)
    for item in items:
        wait_drained(item)
    root=Path.home()/".local/state/quadlet-blue-green"
    root.mkdir(parents=True,exist_ok=True,mode=0o700)
    previous={}
    for x in items:
        guard=root/(x["base"]+".json")
        if guard.exists():
            last=json.loads(guard.read_text())
            require(last.get("active")==x["active"], f'{x["base"]}: release state disagrees with Traefik')
        previous[x["base"]]=guard
    previous_bytes={base:(p.read_bytes() if p.exists() else None) for base,p in previous.items()}
    state=Path(tempfile.mkdtemp(prefix="release-",dir=root))
    (state/"traefik.before.yml").write_bytes(before)
    (state/"traefik.path").write_text(str(route_path))
    after=route_candidate(conf,items)
    (state/"traefik.after.yml").write_bytes(after)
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
        require(route_path.read_bytes()==before,"Traefik route changed concurrently; nothing routed")
        route_touched=True
        atomic(route_path,after,route_mode)
        prove_routes(items,health=True)
        # Observe the switched route briefly while rollback is still armed.
        time.sleep(10)
        require(route_path.read_bytes()==after,"Traefik route changed during stabilization")
        for x in items:
            x["endpoint"]=ready(x,digest)
        prove_routes(items,health=True)
        for x in items:
            p=previous[x["base"]]
            atomic(p,json.dumps(dict(active=x["target"],previous=x["active"],switched_at=time.time(),backup=str(state))).encode(),0o600)
            print(f'BLUE_GREEN_ACTIVE={x["base"]}:{x["target"]} previous={x["active"]}',flush=True)
        print(f"Blue–Green rollout ready; old slots retained; backup: {state}",flush=True)
    except BaseException:
        can_restore=True
        if route_touched:
            try:
                require(route_path.read_bytes() in (before,after),"Traefik config changed during rollback")
                atomic(route_path,before,route_mode)
                prove_routes(items,old=True)
                for x in items:
                    wait_drained(x)
                for base,p in previous.items():
                    original=previous_bytes[base]
                    if original is None: p.unlink(missing_ok=True)
                    else: atomic(p,original,0o600)
            except Exception as rollback_error:
                can_restore=False
                print(f"Traefik rollback not fully verified: {rollback_error}; leave both slots running; backup: {state}",file=sys.stderr)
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
