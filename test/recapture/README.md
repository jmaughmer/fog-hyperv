# SCVMM fixture re-capture and drift check (ADR 0003 §11.4)

The SCVMM mock fixtures are re-recorded from the live lab and checked against
the committed files, so a mock can never drift back to a shape the server no
longer produces. This directory is the mechanism; `fabric` is its first tenant.

## The pieces

| File | Role |
|---|---|
| `fabric.capture.ps1` | READ-ONLY re-record of the fabric read. Replicates `Real#scvmm_fabric_body` (cmdlets, `SCVMM_SECTION_FIELDS`, calculated properties, `SECTIONS` order) and emits it with fog's `Fog-ScvmmJson`. `Get-*` only. |
| `server_info.capture.ps1` | READ-ONLY re-record of the connection probe. Replicates `Scvmm.server_info_body`. |
| `sanitize.py` | Rewrites a raw capture to RFC 2606 placeholders. Deterministic, and it carries no lab identifier — identifiers are matched by shape (GUID, Windows path, dotted name) and field role, never by value. |
| `canon.py` | Canonicalizes a sanitized fixture for the diff: keys and arrays sorted, volatile counters (`free_space`, `AvailableAddresses`) blanked. |
| `drift-check.sh` | The spine: re-record → sanitize → canonicalize → diff. `--check` (default) exits non-zero on drift; `--write` re-records the committed fixture. |

## Running it

From a host that can reach the lab (the sandbox, or anywhere `lab.env` and the
guest-agent transport resolve):

```sh
# prove the committed fixtures still match the live wire shape
test/recapture/drift-check.sh --fixture fabric --check
test/recapture/drift-check.sh --fixture server_info --check

# re-record one after a deliberate server change, then review + run the suite
test/recapture/drift-check.sh --fixture fabric --write
```

`drift-check.sh` locates `run_guest_powershell.sh` and `lab.env` relative to the
repo, and reads `SCVMM_VMID` (and the optional `SCVMM_PS_MODULE`) from `lab.env`
by value only — nothing from them is echoed. Override the location with `GUEST_PS`,
`LAB_ENV`, or `LAB_ROOT`. The capture rides the guest agent on the VMM server and
discovers the server identity at runtime, so no lab hostname is baked in.

## Why the diff is canonical, not byte-for-byte

The committed fixture keeps the live capture's field and array order; the check
compares wire SHAPE. `canon.py` sorts keys and arrays and blanks the counters
that tick on every refresh, so the diff stays silent about enumeration order and
a changed free-space figure, and speaks up only when a field appears or disappears,
a type moves, or an array grows or shrinks. A fabricated shape is exactly what
this caught: bare `Volume1` csv names where the server answers a full mount path.

## Extending to the VM-level fixtures (the §11.4 (b) fast-follow)

The spine is reused unchanged. To re-record a VM-level fixture (P3's NIC add/set,
P8's `network_adapters.get`):

1. Add `<fixture>.capture.ps1` here replicating that request's composition, and
   a `case` in `drift-check.sh` mapping it to its `mock_files` target. If the
   capture needs fields `sanitize.py` does not yet know, extend `ROLE` /
   `NAME_FIELDS` — the rules stay shape- and role-based, never value-based.
2. Record it against a scratch VM (the lab has none today, which is why these
   fixtures are still provisional — see `mock_files/README.md`).
3. `--write` it, review the sanitization, run `bin/test-fog.sh`, commit.
