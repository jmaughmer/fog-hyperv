#!/usr/bin/env bash
# The scratch-VM lifecycle: create → capture → remove.
#
#   test/recapture/vm_lifecycle.sh [--fixture <name>] [--check|--write]
#
# The VM-level fixtures (the NIC add/set answers, the display summary, the VM
# listing) need a placed machine to read from — the lab keeps none between
# rounds. This script creates ONE contained scratch VM through the product API
# (the proven POST /v2/hosts … DELETE /v2/hosts path), captures the four
# fixtures from it, and removes everything again — zero residue is the hard
# constraint: the cleanup trap removes the machine (with an orphan guard for
# the create-race case), sweeps the stranded host rows, cleans the VM dir, and
# verifies VMCOUNT=0 / SBX_DIRS=0 / no sbx-acc host rows. A transient create
# failure is retried ONCE, then recorded.
#
# The four captures (one lifecycle, one tag — the fixtures stay mutually
# consistent):
#
#   listing_async    the listing at the D3 async window (the VM present,
#                    VMId still null pre-placement — the stored-machine shape)
#   display_summary  the compound show read (the post-create state)
#   listing_placed   the listing once the machine is placed (Off, VMId set)
#   nic_add          New-SCVirtualNetworkAdapter — the created adapter row
#   nic_set          Set-SCVirtualNetworkAdapter — the benign re-read row
#
# --fixture filters which fixtures are written/diffed (the captures always all
# run — one machine serves all four). --check (the default) exits non-zero on
# drift against the committed fixture; --write re-records it. The sanitize →
# canonicalize → diff spine is the one drift-check.sh runs (sanitize.py +
# canon.py, reused unchanged).
#
# Channels (live-verified): the adapter and checkpoint surface HANGS
# over the guest-agent channel, so the captures ride the PRODUCT's WinRM
# channel — the display-summary's own composition over
# Get-SCVMMServer -ComputerName localhost — which is also the channel fog's
# Real path rides, so a capture is the same bytes fog would write. The agent
# channel carries the ground-truth reads (the VM status, the CSV dir, the
# residue verification).
#
# lab.env (or the invocation environment) supplies every lab value by NAME —
# nothing from it is echoed, and this file carries no lab identifier:
#   SCVMM_VMID          the VMM server guest (the agent channel)
#   SCVMM_NODE_VMID     a cluster node guest (the CSV write path)
#   SCVMM_SERVER_FQDN   the VMM server (the WinRM endpoint)
#   SCVMM_WINRM_USER    the VMM-server WinRM identity
#   SCVMM_WINRM_PWFILE  its password file, read on the remote host by name
#   SCVMM_PLACE_HOST    the explicit placement host
#   SCVMM_TEMPLATE      the template the scratch VM clones (by name)
#   SCVMM_VM_ROOT       the CSV root the VM dirs live under
#   SCVMM_VM_NETWORK    the VM network the NICs bind
#   HOSTGROUP_ID        the OS-carrier hostgroup the POST requires
#   CR_SCVMM_ID         the SCVMM compute resource (CR_ID overrides)
#   FORMAN_API HV_API_CRED API_CA_BUNDLE SBX_SSH   the product + transport
#   SCVMM_PS_MODULE     optional; the default is the standard install path
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
mock="$repo/lib/fog/hyperv/compute/requests/mock_files"

mode="check"
fixture=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) mode="check"; shift ;;
    --write) mode="write"; shift ;;
    --fixture) fixture="${2:?--fixture needs a name}"; shift 2 ;;
    *) echo "unknown arg $1" >&2; exit 2 ;;
  esac
done
case "$fixture" in
  ""|vm_listing|vm_display_summary|vm_nic_add|vm_nic_set) ;;
  *) echo "unknown fixture '$fixture' (vm_listing|vm_display_summary|vm_nic_add|vm_nic_set)" >&2; exit 2 ;;
esac

sandbox="${LAB_ROOT:-$(cd "$repo/.." && pwd)/hyperv-sandbox}"
guest_ps="${GUEST_PS:-$sandbox/run_guest_powershell.sh}"
lab_env="${LAB_ENV:-$sandbox/lab.env}"
[[ -x "$guest_ps" ]] || { echo "guest transport not found: $guest_ps (set GUEST_PS)" >&2; exit 3; }
# lab.env's relative paths (API_CA_BUNDLE) resolve from the sandbox root — the
# battery's own posture.
cd "$sandbox" || exit 1
[[ -f "$lab_env" ]] && source "$lab_env"

work="$(mktemp -d)"
raw="$work/raw"
mkdir -p "$raw"
trap 'rm -rf "$work"' EXIT

# shellcheck disable=SC1090
: "${SCVMM_VMID:?set SCVMM_VMID in lab.env (the VMM server guest)}"
: "${SCVMM_NODE_VMID:?set SCVMM_NODE_VMID in lab.env (a cluster node guest)}"
: "${SCVMM_SERVER_FQDN:?set SCVMM_SERVER_FQDN (the VMM server, the WinRM endpoint)}"
: "${SCVMM_WINRM_USER:?set SCVMM_WINRM_USER (the VMM-server WinRM identity)}"
: "${SCVMM_WINRM_PWFILE:?set SCVMM_WINRM_PWFILE (its password file, read remotely by name)}"
: "${SCVMM_PLACE_HOST:?set SCVMM_PLACE_HOST (the explicit placement host)}"
: "${SCVMM_TEMPLATE:?set SCVMM_TEMPLATE (the template the scratch VM clones)}"
: "${SCVMM_VM_ROOT:?set SCVMM_VM_ROOT (the CSV root the VM dirs live under)}"
: "${SCVMM_VM_NETWORK:?set SCVMM_VM_NETWORK (the VM network the NICs bind)}"
: "${HOSTGROUP_ID:?set HOSTGROUP_ID (the OS-carrier hostgroup)}"
: "${FORMAN_API:?set FORMAN_API}" "${HV_API_CRED:?set HV_API_CRED}" "${API_CA_BUNDLE:?set API_CA_BUNDLE}"
: "${SBX_SSH:?set SBX_SSH (the product host ssh target)}"
CR_ID="${CR_ID:-${CR_SCVMM_ID:?set CR_SCVMM_ID (the SCVMM compute resource)}}"
module="${SCVMM_PS_MODULE:-C:\\Program Files\\Microsoft System Center\\Virtual Machine Manager\\bin\\psModules\\virtualmachinemanager\\virtualmachinemanager.psd1}"

TAG="sbx-acc-$(date +%s)"
VM_DIR="$SCVMM_VM_ROOT\\$TAG"
HOST_ID=''
TEARDOWN_DONE=0

log() { echo "[$(date -u '+%H:%M:%S')] $*"; }
api() { curl -sS --cacert "$API_CA_BUNDLE" -u "admin:$(<"$HV_API_CRED")" -H 'Content-Type: application/json' "$@"; }

scvmm_agent() { # scvmm_agent <vmid> <timeout-s> <powershell>
  bash "$guest_ps" --vmid "$1" --timeout "$2" --command "$3" 2>&1
}

scvmm_winrm() { # scvmm_winrm <timeout-s> <powershell> — the battery's channel shape
  local ps_b64
  ps_b64=$(printf '%s' "$2" | base64 -w0)
  timeout "$1" ssh -o BatchMode=yes "$SBX_SSH" "sudo tee /tmp/scvmm-ps-$TAG.rb >/dev/null" <<RB
require "winrm"
require "base64"
ps = Base64.decode64("$ps_b64")
c = WinRM::Connection.new(endpoint: "http://${SCVMM_SERVER_FQDN}:5985/wsman", user: "${SCVMM_WINRM_USER}",
                          password: File.read("${SCVMM_WINRM_PWFILE}").strip, transport: :negotiate)
r = c.shell(:cmd) { |sh| sh.run("powershell.exe -NoProfile -EncodedCommand " + Base64.strict_encode64(ps.encode("UTF-16LE"))) }
puts r.stdout
warn r.stderr
RB
  timeout "$1" ssh -o BatchMode=yes "$SBX_SSH" "sudo ruby /tmp/scvmm-ps-$TAG.rb 2>&1; sudo rm -f /tmp/scvmm-ps-$TAG.rb"
}

# --- ground truth + cleanup helpers (the battery's shapes) ---------------------
vm_truth() { # vm_truth <tag> -> VM_STATUS= VMID= ID= (agent channel)
  scvmm_agent "$SCVMM_VMID" 120 "
Import-Module '$module'
\$s = Get-SCVMMServer -ComputerName $SCVMM_SERVER_FQDN -ErrorAction Stop
\$v = @(Get-SCVirtualMachine -VMMServer \$s | Where-Object { \$_.Name -eq '$1' -or \$_.Name -like '$1.*' }) | Select-Object -First 1
if (\$null -eq \$v) { Write-Output 'VM_STATUS=ABSENT'; return }
Write-Output ('VM_STATUS=' + \$v.Status + ' VMID=' + \$v.VMId + ' ID=' + \$v.ID)
" | grep -E 'VM_STATUS=' | head -1
}

vm_status() { vm_truth "$1" | sed -n 's/^VM_STATUS=\([A-Za-z]*\).*/\1/p'; }

sweep_stranded() {
  local rows h
  # The row's name is FQDN-ified, so the sweep matches fuzzily and takes every
  # match (an exact-name sweep misses it).
  rows=$(api -G "$FORMAN_API/v2/hosts" -d per_page=10 --data-urlencode "search=name ~ $TAG" | jq -r '.results[]?.id' 2>/dev/null) || true
  for h in $rows; do
    api -X DELETE "$FORMAN_API/v2/hosts/$h" >/dev/null || true
    log "swept a stranded host row ($h)"
  done
}

orphan_remove() { # the machine outlived its host row: remove it with fog's own remove shape
  local ps_b64
  ps_b64=$(printf '%s' "
Import-Module '$module'
\$s = Get-SCVMMServer -ComputerName localhost -TCPPort 8100 -ErrorAction Stop
\$v = @(Get-SCVirtualMachine -VMMServer \$s | Where-Object { \$_.Name -eq '$TAG' -or \$_.Name -like '$TAG.*' }) | Select-Object -First 1
if (\$null -eq \$v) { Write-Output 'VM=ABSENT'; return }
Write-Output ('VM=PRESENT STATUS=' + \$v.Status)
if (\$v.Status -match 'Running|Starting') { \$null = Stop-SCVirtualMachine -VM \$v }
\$null = Remove-SCVirtualMachine -VM \$v
Write-Output 'REMOVE_ISSUED'
" | base64 -w0)
  timeout 240 ssh -o BatchMode=yes "$SBX_SSH" "sudo tee /tmp/scvmm-ps-orphan-$TAG.rb >/dev/null" <<RB
require "winrm"
require "base64"
ps = Base64.decode64("$ps_b64")
c = WinRM::Connection.new(endpoint: "http://${SCVMM_SERVER_FQDN}:5985/wsman", user: "${SCVMM_WINRM_USER}",
                          password: File.read("${SCVMM_WINRM_PWFILE}").strip, transport: :negotiate)
r = c.shell(:cmd) { |sh| sh.run("powershell.exe -NoProfile -EncodedCommand " + Base64.strict_encode64(ps.encode("UTF-16LE"))) }
puts r.stdout
warn r.stderr
RB
  timeout 240 ssh -o BatchMode=yes "$SBX_SSH" "sudo ruby /tmp/scvmm-ps-orphan-$TAG.rb 2>&1; sudo rm -f /tmp/scvmm-ps-orphan-$TAG.rb"
}

teardown() {
  [[ $TEARDOWN_DONE = 1 ]] && return
  TEARDOWN_DONE=1
  log "teardown begins"
  if [[ -n $HOST_ID ]]; then
    local code deadline st
    code=$(api -o /dev/null -w '%{http_code}' -X DELETE "$FORMAN_API/v2/hosts/$HOST_ID")
    log "host DELETE: HTTP $code"
    deadline=$(( $(date +%s) + 600 ))
    while [[ $(date +%s) -lt $deadline ]]; do
      st=$(vm_status "$TAG")
      [[ $st == ABSENT ]] && break
      sleep 10
    done
    st=$(vm_status "$TAG")
    if [[ $st != ABSENT ]]; then
      # The machine outlived the delete (the create-race case: SCVMM refuses
      # removing an UnderCreation machine and the host row goes anyway).
      log "the machine outlived the host delete ($st) — orphan removal"
      orphan_remove | grep -E 'VM=|REMOVE_ISSUED' | sed 's/^/  /'
      deadline=$(( $(date +%s) + 600 ))
      while [[ $(date +%s) -lt $deadline ]]; do
        st=$(vm_status "$TAG")
        [[ $st == ABSENT ]] && break
        sleep 10
      done
    fi
    log "machine after delete: $(vm_status "$TAG")"
  fi
  sweep_stranded
  local d
  d=$(scvmm_agent "$SCVMM_NODE_VMID" 120 "if ((Test-Path '$VM_DIR') -and -not (Get-ChildItem '$VM_DIR')) { Remove-Item '$VM_DIR' -Force; Write-Output 'DIR_CLEANED' } elseif (Test-Path '$VM_DIR') { Write-Output ('DIR_LEFT: ' + (Get-ChildItem '$VM_DIR' | Measure-Object).Count + ' item(s)') } else { Write-Output 'DIR_GONE' }")
  log "dir hygiene: $(grep -o 'DIR_[A-Z]*.*' <<<"$d" | head -1)"
  log "zero-residue verification:"
  scvmm_agent "$SCVMM_VMID" 120 "
Import-Module '$module'
\$s = Get-SCVMMServer -ComputerName $SCVMM_SERVER_FQDN -ErrorAction Stop
Write-Output ('VMCOUNT=' + @(Get-SCVirtualMachine -VMMServer \$s).Count)
\$roots = @('C:\ClusterStorage\Volume1','C:\ClusterStorage\Volume2','C:\ClusterStorage\Volume3')
\$all = @()
foreach (\$r in \$roots) { if (Test-Path \$r) { \$all += @(Get-ChildItem \$r -Directory -Recurse -ErrorAction SilentlyContinue) } }
\$n = @(\$all | Where-Object { \$_.Name -like 'sbx-*' }).Count
Write-Output ('SBX_DIRS=' + \$n)
" | grep -E 'VMCOUNT=|SBX_DIRS=' | sed 's/^/  /'
  local rows
  rows=$(api -G "$FORMAN_API/v2/hosts" -d per_page=100 --data-urlencode 'search=name ~ sbx-acc-' | jq -r '.subtotal // (.results|length)' 2>/dev/null) || rows=ERR
  log "  sbx-acc host rows=${rows}"
  log "teardown complete"
}
trap 'teardown; rm -rf "$work"' EXIT

# --- capture machinery (the spine: render → run → extract → sentinel check) ----
render() { # render <profile> <out.ps1> [PLACEHOLDER VALUE]...
  # Placeholder substitution + payload minification: full-line comments and
  # blank lines drop, so the UTF-16LE -EncodedCommand payload stays under the
  # cmd.exe command-line ceiling (measured: a commented profile failed with
  # "The command line is too long"). The committed profile keeps its
  # provenance header; the rendered payload is the same code, pure ASCII.
  python3 - "$1" "$2" "${@:3}" <<'PY'
import sys
src, dst = sys.argv[1], sys.argv[2]
t = open(src).read()
rest = sys.argv[3:]
for i in range(0, len(rest) - 1, 2):
    t = t.replace(rest[i], rest[i + 1])
lines = [l for l in t.splitlines() if l.strip() and not l.strip().startswith('#')]
open(dst, 'w').write('\n'.join(lines) + '\n')
PY
}

extract_json() { # extract_json <in.out> — the first decodable {...} on stdout
  python3 - "$1" <<'PY'
import json, sys
t = open(sys.argv[1], errors='replace').read()
i = t.find('{')
while i != -1:
    try:
        obj, end = json.JSONDecoder().raw_decode(t, i)
    except ValueError:
        i = t.find('{', i + 1)
    else:
        sys.stdout.write(json.dumps(obj))
        sys.exit(0)
sys.exit(1)
PY
}

capture() { # capture <name> <profile-basename> <timeout-s> [PLACEHOLDER VALUE]...
  local name=$1 profile=$2 timeout=$3; shift 3
  local out="$raw/$name.json"
  log "capture $name (winrm) ..."
  if ! render "$here/$profile.capture.ps1" "$work/$name.ps1" __SCVMM_MODULE__ "$module" "$@"; then
    log "CAPTURE $name: the profile did not render"; return 1
  fi
  scvmm_winrm "$timeout" "$(cat "$work/$name.ps1")" > "$raw/$name.out" 2>&1
  if ! extract_json "$raw/$name.out" > "$out.tmp"; then
    rm -f "$out.tmp"
    log "CAPTURE $name: no decodable JSON; tail of output:"
    tail -c 400 "$raw/$name.out" | sed 's/^/  /'
    return 1
  fi
  mv "$out.tmp" "$out"
  if jq -e 'has("fog_error")' >/dev/null 2>&1 < "$out"; then
    log "CAPTURE $name answered a sentinel: $(head -c 300 "$out")"
    return 1
  fi
  log "capture $name: ok ($(wc -c < "$out") bytes)"
}

# --- 0. baseline reads -----------------------------------------------------------
log "=== scratch-VM lifecycle — tag $TAG ==="
FABRIC_BEFORE=$(api "$FORMAN_API/v2/compute_resources/$CR_ID/scvmm_fabric")
jq -r '.fabric.mac_pools[]? | "  mac-pool available before: " + (.available_addresses|tostring)' <<<"$FABRIC_BEFORE"
VMNET_ID=$(jq -r --arg n "$SCVMM_VM_NETWORK" '.fabric.vm_networks[]? | select(.name == $n) | .id // empty' <<<"$FABRIC_BEFORE")
TMPL_ID=$(jq -r --arg n "$SCVMM_TEMPLATE" '.fabric.vm_templates[]? | select(.name == $n) | .id // empty' <<<"$FABRIC_BEFORE")
if [[ -z $VMNET_ID || -z $TMPL_ID ]]; then
  log "FATAL: the fabric carries no VM network '$SCVMM_VM_NETWORK' or no template '$SCVMM_TEMPLATE'"; exit 1
fi
log "fabric refs resolved (vm-network + template present)"

log "pre-creating the VM dir on the CSV"
D=$(scvmm_agent "$SCVMM_NODE_VMID" 120 "New-Item -ItemType Directory -Path '$VM_DIR' -Force | Out-Null; Write-Output ('DIR_OK=' + (Test-Path '$VM_DIR'))")
grep -q 'DIR_OK=True' <<<"$D" || { log "FATAL: could not pre-create the VM dir"; exit 1; }
log "VM dir exists"

# --- 1. create (the battery's leg-1b shape: NIC-bearing template clone) ---------
ATTRS=$(jq -n --arg host "$SCVMM_PLACE_HOST" --arg tmpl "$TMPL_ID" \
  --arg path "$VM_DIR" --arg notes "$TAG" \
  '{ vm_host: $host, vm_template_id: $tmpl, placement_path: $path, notes: $notes }')
BODY=$(jq -n --arg name "$TAG" --argjson cr "$CR_ID" --argjson attrs "$ATTRS" \
  --argjson hg "$HOSTGROUP_ID" --arg vmnet "$VMNET_ID" \
  '{ host: { name: $name, compute_resource_id: $cr, hostgroup_id: $hg,
             build: false, managed: true, compute_attributes: $attrs,
             interfaces_attributes: { "0": { type: "interface", managed: true, primary: true,
                                             compute_attributes: { vm_network_id: $vmnet } } } } }')

log "POST /v2/hosts (attempt 1)"
RESP=$(api -w '\nCODE=%{http_code}' -X POST "$FORMAN_API/v2/hosts" -d "$BODY")
CODE=${RESP##*CODE=}
BODYONLY=${RESP%%$'\n'CODE=*}
HOST_ID=$(jq -r '.id // empty' <<<"$BODYONLY")
if [[ ! $CODE == 2* || -z $HOST_ID ]]; then
  log "create attempt 1 refused (HTTP $CODE): $(head -c 300 <<<"$BODYONLY" | tr '\n' ' ')"
  sweep_stranded
  sleep 30
  log "POST /v2/hosts (attempt 2 — the one retry)"
  RESP=$(api -w '\nCODE=%{http_code}' -X POST "$FORMAN_API/v2/hosts" -d "$BODY")
  CODE=${RESP##*CODE=}
  BODYONLY=${RESP%%$'\n'CODE=*}
  HOST_ID=$(jq -r '.id // empty' <<<"$BODYONLY")
  [[ $CODE == 2* && -n $HOST_ID ]] || { log "FATAL: the create failed twice — recorded, no VM to capture"; exit 1; }
fi
log "host $HOST_ID created — orchestration queued"

# --- 2. wait Off; catch the D3 async window --------------------------------------
DEADLINE=$(( $(date +%s) + ${SCVMM_CREATE_TIMEOUT:-1200} ))
ASYNC_DONE=0
ST=''; VMID=''; SCVMM_ROW_ID=''
while [[ $(date +%s) -lt $DEADLINE ]]; do
  TRUTH=$(vm_truth "$TAG")
  ST=$(sed -n 's/^VM_STATUS=\([A-Za-z]*\).*/\1/p' <<<"$TRUTH")
  VMID=$(sed -n 's/^VM_STATUS=[A-Za-z]* VMID=\([^ ]*\).*/\1/p' <<<"$TRUTH")
  SCVMM_ROW_ID=$(sed -n 's/^VM_STATUS=[A-Za-z]* VMID=[^ ]* ID=\([^ ]*\).*/\1/p' <<<"$TRUTH")
  case $ST in
    Off|PowerOff)
      [[ -n $VMID ]] && break ;;
    CreationFailed|JobFailed|Error)
      log "FATAL: the SCVMM create failed (status $ST): $TRUTH"; exit 1 ;;
  esac
  if [[ $ASYNC_DONE = 0 && $ST != ABSENT && -z $VMID ]]; then
    log "the D3 async window is open (status $ST, VMId empty) — capturing the listing"
    capture listing_async vm_listing 180 || { log "the async-window capture failed — continuing"; ASYNC_DONE=1; }
    ASYNC_DONE=1
  fi
  sleep 10
done
if [[ ! ( $ST == Off || $ST == PowerOff ) || -z $VMID ]]; then
  log "FATAL: the machine never answered Off with a VMId (status=${ST:-none}, vmid=${VMID:-none})"
  exit 1
fi
log "machine Off with VMId (SCVMM ID $SCVMM_ROW_ID)"

# Wait for Foreman's ScvmmJobWait to finish reconciling host.uuid and static MACs.
RECON_DEADLINE=$(( $(date +%s) + 180 ))
while [[ $(date +%s) -lt $RECON_DEADLINE ]]; do
  HJSON=$(api "$FORMAN_API/v2/hosts/$HOST_ID" 2>/dev/null || true)
  HUUID=$(jq -r '.uuid // empty' <<<"$HJSON" | tr 'A-F' 'a-f')
  HMAC=$(jq -r '.interfaces[0].mac // empty' <<<"$HJSON")
  if [[ "$HUUID" == "$(tr 'A-F' 'a-f' <<<"$VMID")" && -n "$HMAC" ]]; then
    log "Foreman host $HOST_ID reconciled (uuid=$HUUID, primary mac=$HMAC)"
    break
  fi
  sleep 3
done

# AFTER_PLACED names a script to run on the placed machine in place of the
# captures. It is sourced, so it has this script's functions and variables.
if [[ -n ${AFTER_PLACED:-} ]]; then
  source "$AFTER_PLACED"; after_rc=$?
  teardown
  exit "$after_rc"
fi

# --- 3. the captures --------------------------------------------------------------
capture display_summary vm_display_summary 240 __SCVMM_VM__ "$VMID" || exit 1
NIC1=$(jq -r '.network_adapters[0].ID // empty' "$raw/display_summary.json")
AD_COUNT=$(jq -r '.network_adapters | length' "$raw/display_summary.json")
log "display summary: $AD_COUNT adapter(s)"
[[ -n $NIC1 ]] || { log "FATAL: the display summary carries no adapter"; exit 1; }

capture listing_placed vm_listing 180 || exit 1

capture nic_add vm_nic_add 240 __SCVMM_VM__ "$VMID" __SCVMM_VMNET__ "$VMNET_ID" || exit 1
NIC2=$(jq -r '.network_adapter.ID // empty' "$raw/nic_add.json")
log "nic add answered adapter ${NIC2:0:8}..."
AD_AFTER=$(scvmm_winrm 180 "
Import-Module '$module'
\$s = Get-SCVMMServer -ComputerName localhost -TCPPort 8100 -ErrorAction Stop
\$fogVM = @(Get-SCVirtualMachine -VMMServer \$s | Where-Object { \$_.VMId -eq '$VMID' -or \$_.ID -eq '$VMID' }) | Select-Object -First 1
Write-Output ('ADAPTERS=' + @(Get-SCVirtualNetworkAdapter -VM \$fogVM -VMMServer \$s).Count)
" | grep -o 'ADAPTERS=[0-9]*' | head -1)
log "adapter ground truth after the add: ${AD_AFTER:-none} (expected $((AD_COUNT + 1)))"

capture nic_set vm_nic_set 240 __SCVMM_VM__ "$VMID" __SCVMM_ADAPTER__ "$NIC1" __SCVMM_VMNET__ "$VMNET_ID" || exit 1

# --- 4. teardown (the trap would also run it; do it explicitly on success) --------
teardown

# --- 5. the fabric-after read (MAC-pool grants released?) -------------------------
FABRIC_AFTER=$(api "$FORMAN_API/v2/compute_resources/$CR_ID/scvmm_fabric")
jq -r '.fabric.mac_pools[]? | "  mac-pool available after: " + (.available_addresses|tostring)' <<<"$FABRIC_AFTER"

# --- 6. the fixture spine: sanitize → (write | canonical diff) --------------------
# The (a) spine's last two steps, reused unchanged: sanitize.py to the RFC 2606
# fixture shape, canon.py on both sides, the diff about wire SHAPE.

drift_rc=0
want() { [[ -z $fixture || $fixture == "$1" ]]; }

spine_write() { # spine_write <target> <sanitized-file>
  cp "$2" "$mock/$1"
  log "wrote $mock/$1 from the live capture"
}

spine_check() { # spine_check <target> <sanitized-file>
  local target="$1" sanitized="$2"
  python3 "$here/canon.py" < "$sanitized" > "$work/canon.live"
  python3 "$here/canon.py" < "$mock/$target" > "$work/canon.committed"
  if diff -u "$work/canon.committed" "$work/canon.live" > "$work/diff"; then
    log "no drift: $target matches the live wire shape"
  else
    log "DRIFT: the live wire shape of $target moved from the committed fixture:"
    sed 's/^/  /' "$work/diff"
    log "re-run with --write to re-record it (then review the sanitization + re-run the suite)."
    drift_rc=1
  fi
}

single() { # single <fixture-name> <target> <sanitize-mode> <raw-file>
  local fname="$1" target="$2" smode="$3" src="$4"
  want "$fname" || return 0
  if [[ ! -s $src ]]; then
    log "the $src capture is missing — $target skipped"
    drift_rc=1
    return 0
  fi
  python3 "$here/sanitize.py" "$smode" < "$src" > "$work/$target.sanitized"
  if [[ $mode == write ]]; then
    spine_write "$target" "$work/$target.sanitized"
  else
    spine_check "$target" "$work/$target.sanitized"
  fi
}

# get_scvmm_vm.json — the listing fixture: the one machine at its two measured
# identity states, the async-window row first (a lookup by the SCVMM ID answers
# the stored-machine shape), then the placed row. The two rows sanitize through
# the same deterministic rules, so their shared identifiers stay cross-referenced.
if want vm_listing; then
  if [[ -s $raw/listing_async.json && -s $raw/listing_placed.json ]]; then
    python3 - "$here/sanitize.py" "$raw/listing_async.json" "$raw/listing_placed.json" > "$work/get_scvmm_vm.json.sanitized" <<'PY'
import json, subprocess, sys
sanitize, *paths = sys.argv[1:]
rows = []
for p in paths:
    out = subprocess.run([sys.executable, sanitize, 'vm_listing'], stdin=open(p),
                         capture_output=True, text=True, check=True).stdout
    rows.extend(json.loads(out))
sys.stdout.write(json.dumps(rows, indent=2, ensure_ascii=False) + '\n')
PY
    if [[ $mode == write ]]; then
      spine_write get_scvmm_vm.json "$work/get_scvmm_vm.json.sanitized"
    else
      spine_check get_scvmm_vm.json "$work/get_scvmm_vm.json.sanitized"
    fi
  else
    log "the listing captures are incomplete — get_scvmm_vm.json skipped"
    drift_rc=1
  fi
fi

single vm_display_summary get_scvmm_vm_display_summary.json vm_summary "$raw/display_summary.json"
single vm_nic_add add_scvmm_vm_network_adapter.json vm_nic "$raw/nic_add.json"
single vm_nic_set set_scvmm_vm_network_adapter.json vm_nic "$raw/nic_set.json"

log "the run's raw captures (evidence) were in $raw — the work dir is removed with the trap"
exit $drift_rc

