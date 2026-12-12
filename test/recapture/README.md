# SCVMM fixture re-capture and drift check (ADR 0003 §11.4)

The SCVMM mock fixtures are re-recorded from the live lab and checked against
the committed files, so a mock can never drift back to a shape the server no
longer produces. This directory is the mechanism; `fabric` was its first
tenant, and the §11.4(b) fast-follow added the VM-level fixtures — re-recorded
through ONE contained scratch VM, removed again with zero residue.

## The pieces

| File | Role |
|---|---|
| `fabric.capture.ps1` | READ-ONLY re-record of the fabric read. Replicates `Real#scvmm_fabric_body` (cmdlets, `SCVMM_SECTION_FIELDS`, calculated properties, `SECTIONS` order) and emits it with fog's `Fog-ScvmmJson`. `Get-*` only. |
| `server_info.capture.ps1` | READ-ONLY re-record of the connection probe. Replicates `Scvmm.server_info_body`. |
| `vm_listing.capture.ps1` | Re-record of the central VM listing. Replicates `scvmm_vm_listing_body` (`SCVMM_VM_FIELDS`, calculated `Status`/`HasCheckpoints`). Rides the D3 async window (the VM present, `VMId` still null) and the placed state. |
| `vm_display_summary.capture.ps1` | Re-record of the compound show read. Replicates `scvmm_display_summary_body` (the D3 lookup, the checkpoint count, the four child sections). |
| `vm_nic_add.capture.ps1` | Re-record of the NIC add — `New-SCVirtualNetworkAdapter` with the named fabric parameters + `-Synthetic`, the measured-landable no-LS shape. A WRITE verb against the scratch VM's own adapter set. |
| `vm_nic_set.capture.ps1` | Re-record of the NIC set — the benign same-network edit (the battery leg 2a shape; `Set-` carries no logical-switch parameter, measured) and the re-read answer row. |
| `vm_lifecycle.sh` | The §11.4(b) scratch-VM lifecycle: create ONE contained VM through the product API (the proven `POST /v2/hosts` … `DELETE /v2/hosts` path), capture the four VM fixtures from it, remove everything again — zero residue verified (VMCOUNT=0, CSV dirs swept, no stranded host rows). A transient create failure is retried ONCE; an orphaned machine (the create-race case) is removed directly. |
| `sanitize.py` | Rewrites a raw capture to RFC 2606 placeholders. Deterministic, and it carries no lab identifier — identifiers are matched by shape (GUID, Windows path, dotted name) and field role, never by value. The VM modes trim the wire answer to the shape `handle_mock_response` reads and resolve the machine-name components inside placement paths. |
| `canon.py` | Canonicalizes a sanitized fixture for the diff: keys and arrays sorted, volatile values (`free_space`, `AvailableAddresses`, and the VM-level identities — every scratch machine draws fresh GUIDs) blanked. |
| `drift-check.sh` | The spine: re-record → sanitize → canonicalize → diff. `--check` (default) exits non-zero on drift; `--write` re-records the committed fixture. The fabric/server_info fixtures re-record READ-ONLY; the VM-level fixtures delegate to `vm_lifecycle.sh` (a placed machine is the only honest source). |

## Running it

From a host that can reach the lab (the sandbox, or anywhere `lab.env` and the
guest-agent transport resolve):

```sh
# prove the committed fabric fixtures still match the live wire shape (READ-ONLY)
test/recapture/drift-check.sh --fixture fabric --check
test/recapture/drift-check.sh --fixture server_info --check

# re-record the VM-level fixtures (creates + removes ONE scratch VM — zero residue)
test/recapture/drift-check.sh --fixture vm_listing --write
test/recapture/vm_lifecycle.sh --check        # all four VM fixtures, check mode

# re-record one fabric fixture after a deliberate server change, then review + run the suite
test/recapture/drift-check.sh --fixture fabric --write
```

`drift-check.sh` locates `run_guest_powershell.sh` and `lab.env` relative to the
repo, and reads `SCVMM_VMID` (and the optional `SCVMM_PS_MODULE`) from `lab.env`
by value only — nothing from them is echoed. Override the location with
`GUEST_PS`, `LAB_ENV`, or `LAB_ROOT`. The capture rides the guest agent on the
VMM server and discovers the server identity at runtime, so no lab hostname is
baked in. `vm_lifecycle.sh` reads every lab value by NAME from `lab.env` / the
invocation environment (its header lists them all — the WinRM endpoint
identity, the placement host, the template, the VM network, the CR, the
hostgroup); this file carries no lab identifier.

## Why the diff is canonical, not byte-for-byte

The committed fixture keeps the live capture's field and array order; the check
compares wire SHAPE. `canon.py` sorts keys and arrays and blanks the counters
that tick on every refresh, so the diff stays silent about enumeration order and
a changed free-space figure, and speaks up only when a field appears or
disappears, a type moves, or an array grows or shrinks. A fabricated shape is
exactly what this caught: bare `Volume1` csv names where the server answers a
full mount path. The §11.4(b) addition blanks the VM-level identities for the
same reason: every scratch machine draws fresh GUIDs, so those values can never
be stable across re-records — the check compares the shape, while the committed
fixtures keep the cross-references (sanitize.py's value-keyed cache).

## The VM-level fixtures — how §11.4(b) recorded them

The VM fixtures need a placed machine; the lab keeps none between rounds. The
lifecycle creates ONE contained scratch VM (a NIC-bearing template clone, the
battery's leg-1b shape, explicit host) and captures from it:

* **Channels (measured, evidence 25/33):** the adapter and checkpoint surface
  HANGS over the guest-agent channel, so the captures ride the PRODUCT's WinRM
  channel — the display-summary's own composition over
  `Get-SCVMMServer -ComputerName localhost` — which is also the channel fog's
  Real path rides, so a capture is the same bytes fog would write. The agent
  channel carries the ground-truth reads (VM status, the CSV dir, the residue
  verification).
* **Payload shape:** the WinRM harness rides `-EncodedCommand` on a cmd.exe
  command line (measured ceiling ~8191 chars), so the driver renders a
  minified payload — comments and blank lines drop, the committed profile keeps
  its provenance header — and the profiles stay pure ASCII (the harness's
  UTF-16LE encoding rejects non-ASCII bytes).
* **The D3 async window is a capture point:** the create job's window
  (`UnderCreation`, `VMId` still null) is the honest live source for the
  stored-machine shape — `get_scvmm_vm.json` carries the one machine at both
  measured identity states, the async-window row first.
* **The listing capture** runs twice per lifecycle: at the window, and again
  once the machine is placed (Off, VMId set).

## Extending it further

The spine is generic: add a `<fixture>.capture.ps1` replicating the request's
composition, a `case` in `drift-check.sh` pointing at the fixture (and a
lifecycle capture point if it needs a machine), and — if the capture carries
fields `sanitize.py` does not yet know — extend `ROLE` / `NAME_FIELDS` / the
path rules. The rules stay shape- and role-based, never value-based.
