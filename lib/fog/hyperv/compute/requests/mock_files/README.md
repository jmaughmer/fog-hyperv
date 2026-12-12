# Mock fixtures

Each `mock_files/<request>.json` is the JSON a request's PowerShell would have
written: `Fog::Hyperv::Compute::Mock#handle_mock_response` reads it, uncamelizes the
keys and, when the caller asked for specific fields, slices the objects down to
them. So the shapes here are what the cmdlets answer, not what a model wants.

Fixtures come in three kinds, and the difference matters while the failover
cluster and SCVMM work is in progress:

* **captured** — taken from a real Hyper-V host (Windows 11 build 26300) through
  the same `ConvertTo-Json` the real requests emit, then trimmed.
  `get_vm_host.json`, `get_vm.json`, `get_vm_switch.json` and the rest of the
  single-host set are this kind.
* **captured from the SCVMM lab, and drift-checked** — `get_scvmm_fabric.json`
  and `get_scvmm_server_info.json` were re-recorded from the live SCVMM server
  (READ-ONLY, `Get-*` only) through the same projection the real requests
  compose, then sanitized to RFC 2606 placeholders. `test/recapture/` re-records
  and re-sanitizes them and diffs the canonical result against these files, so a
  wire-shape change on the server fails the check instead of silently stale-ing
  the mock. The capture carries the live shape the fabricated fixtures missed:
  csvs name the full `C:\ClusterStorage\VolumeN` mount path, cluster
  `VirtualizationPlatform` and VM-network `IsolationType` are enum integers, a
  single cloud host group serializes as a scalar, and a template's
  `OperatingSystem` is a nested object.
* **provisional** — written from Microsoft's documented output because the
  surface it describes has not been reachable yet:
  * `get_cluster_shared_volume.json`, `get_cluster_virtual_machine_role.json`,
    and the `mock-node2` / `MOCK-NODE2` entries (the failover-cluster set).
  * The Phase 2 SCVMM request fixtures — the VM listing and lookup, the display
    summary, the compound create and its job read, the edit/power/refresh verbs,
    the NIC CRUD, the MAC/IP grants and revocation, and the disk operations.
    These stay provisional *until a VM exists*: recording the NIC add/set and
    network-adapter-lookup shapes (ADR 0003 §11.4's P3 and P8) needs a placed
    machine to read from, and the lab has none. Re-record them through
    `test/recapture/` the same way — add a capture profile, point the drift
    check at the fixture — once one does.

The provisional set describes one two-node cluster — `mock-cluster` on nodes
`mock-host` and `mock-node2`, with shared volumes `Volume1` and `Volume2` under
`C:\ClusterStorage` — and `get_vm_host.json` carries a matching `MOCK-NODE2` so
the host answers look like the two-node cluster they belong to. Property
names follow the cmdlet documentation; the values are invented. Re-capture every
one of them against the lab and keep the names, or the unit tests will keep
passing on a shape a real cluster never produces.

Nothing in the fixtures is secret. The captured SCVMM set carries no lab
identifier: `test/recapture/sanitize.py` rewrites names, GUIDs, and MAC ranges
to placeholders and keeps only the standard `C:\ClusterStorage` mount paths (the
wire shape itself), so a re-record can be committed without a privacy review.
