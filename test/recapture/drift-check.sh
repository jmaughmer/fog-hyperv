#!/usr/bin/env bash
# Drift-check and re-record for the SCVMM mock fixtures (ADR 0003 §11.4).
#
#   bin/... recapture/drift-check.sh --fixture <name> [--check|--write]
#
# Re-records a fixture from the live lab, sanitizes it (sanitize.py), and
# compares the canonical form (canon.py) against the committed fixture.
# --check (the default) exits non-zero when the live wire shape has drifted;
# --write replaces the committed fixture with the fresh sanitized capture.
#
# The fabric fixtures re-record READ-ONLY (Get-* only, through the sandbox
# guest agent). The VM-level fixtures need a placed machine to read from, so
# their capture step IS the scratch-VM lifecycle (vm_lifecycle.sh): create ONE
# contained VM through the product API, capture, remove it again — zero residue
# is verified (VMCOUNT=0, the CSV dirs swept, no stranded host rows). One
# lifecycle captures all four VM fixtures; --fixture filters which are written
# or diffed.
#
# This is the spine (b) extends: add a capture profile + a case below pointing
# at the VM-level fixtures and the re-record -> sanitize -> canonicalize -> diff
# machinery is reused unchanged.
#
# Run where the lab is reachable. It needs the sandbox guest-agent transport and
# lab.env (for SCVMM_VMID and the optional SCVMM_PS_MODULE); both are located
# relative to this repo by default and can be overridden:
#   GUEST_PS  path to run_guest_powershell.sh
#   LAB_ENV   path to lab.env
#   LAB_ROOT  the sandbox root (parent of this repo's parent)
# The VM-level lifecycle reads its lab values from lab.env / the invocation
# environment by NAME (see vm_lifecycle.sh's header for the full list).
set -euo pipefail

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
  fabric)
    profile="$here/fabric.capture.ps1"
    out="$mock/get_scvmm_fabric.json"
    sanitize_mode="fabric" ;;
  server_info)
    profile="$here/server_info.capture.ps1"
    out="$mock/get_scvmm_server_info.json"
    sanitize_mode="server" ;;
  vm_listing|vm_display_summary|vm_nic_add|vm_nic_set)
    # The VM-level fixtures ride the scratch-VM lifecycle (a placed machine is
    # the only honest source; the lifecycle removes it again — zero residue).
    exec "$here/vm_lifecycle.sh" "--$mode" --fixture "$fixture" ;;
  *)
    echo "unknown fixture '$fixture' (fabric|server_info|vm_listing|vm_display_summary|vm_nic_add|vm_nic_set)" >&2; exit 2 ;;
esac

# --- locate the lab transport + environment ---------------------------------
sandbox="${LAB_ROOT:-$(cd "$repo/.." && pwd)/hyperv-sandbox}"
guest_ps="${GUEST_PS:-$sandbox/run_guest_powershell.sh}"
lab_env="${LAB_ENV:-$sandbox/lab.env}"
[[ -x "$guest_ps" ]] || { echo "guest transport not found: $guest_ps (set GUEST_PS)" >&2; exit 3; }

# lab.env supplies SCVMM_VMID (the VMM server guest) and, optionally, the module
# path. Sourced for its values only; nothing from it is echoed.
[[ -f "$lab_env" ]] && source "$lab_env"
: "${SCVMM_VMID:?set SCVMM_VMID in lab.env (the VMM server guest id)}"
module="${SCVMM_PS_MODULE:-C:\\Program Files\\Microsoft System Center\\Virtual Machine Manager\\bin\\psModules\\virtualmachinemanager\\virtualmachinemanager.psd1}"

# --- re-record (READ-ONLY) and sanitize -------------------------------------
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

python3 -c 'import sys; t = open(sys.argv[1]).read(); sys.stdout.write(t.replace("__SCVMM_MODULE__", sys.argv[2]))' \
  "$profile" "$module" > "$work/capture.ps1"

"$guest_ps" --vmid "$SCVMM_VMID" --timeout 200 --command "$(cat "$work/capture.ps1")" \
  > "$work/raw.out" 2> "$work/raw.err"

# The guest agent may append a trailing status line; keep the JSON payload.
python3 -c 'import re, sys; t = open(sys.argv[1]).read(); m = re.search(r"\{.*\}", t, re.S); sys.stdout.write(m.group(0) if m else "")' \
  "$work/raw.out" > "$work/raw.json"
[[ -s "$work/raw.json" ]] || { echo "capture produced no JSON; guest stderr:" >&2; tail -c 400 "$work/raw.err" >&2; exit 4; }

python3 "$here/sanitize.py" "$sanitize_mode" < "$work/raw.json" > "$work/sanitized.json"

if [[ "$mode" == "write" ]]; then
  cp "$work/sanitized.json" "$out"
  echo "wrote $out from the live capture"
  exit 0
fi

# --- check: canonical diff, fail on drift -----------------------------------
python3 "$here/canon.py" < "$work/sanitized.json" > "$work/canon.live"
python3 "$here/canon.py" < "$out" > "$work/canon.committed"
if diff -u "$work/canon.committed" "$work/canon.live" > "$work/diff"; then
  echo "no drift: $fixture matches the live wire shape"
  exit 0
fi

echo "DRIFT: the live wire shape of $fixture moved from the committed fixture:" >&2
cat "$work/diff" >&2
echo >&2
echo "re-run with --write to re-record it (then review the sanitization + re-run the suite)." >&2
exit 1
