## v0.3.0

- Make `Server#reboot` restart the machine through its operating system instead of cutting the power, and add `Server#reset` and `Server#poweroff`, which Foreman's power actions call
- Rate the hosts of nested SCVMM host groups as well when a machine is created in a host group
- Accept file shares on servers whose name has a dot or a hyphen, and remove machines and disks that are stored on a file share. A share that the WinRM session cannot open keeps its files, and the log names them
- Accept host and node names with an underscore, which Windows allows
- Check the host name, dates and chain of the server certificate when `ca_thumbprint` names a CA. Any certificate of that CA was accepted for any host
- Keep boot disk pull addresses and key protectors out of the debug log and of `PSError`, and the password out of `Compute#inspect`
- Add failover cluster support: `Cluster`, `ClusterNode`, `ClusterSharedVolume`, and `ClusterVirtualMachineRole` models with capacity reads, role creation and removal (optional node-identity guard), owner-node writes, and auto-failback configuration
- Add `attach_vm_boot_dvd` compound request with Gen-1 BIOS and Gen-2 UEFI/Secure Boot template support
- Add `convert_vm_network_adapter` compound request: take a legacy NIC off a machine and add a synthetic one in its place in one shell, carrying a materialized MAC and the switch across, with read-back verification and a best-effort legacy restore on disagreement
- Add `eject_vm_dvd_drive` and DVD drive management: add, attach, read, set, and remove a drive under the mock as well
- Add `fetch_url_to_path`: a streaming, resumable, SHA-256-verified HTTP pull with constant-memory buffering and a per-call dynamic operation timeout
- Add `remove_file` and batched `remove_files` with `ContainedPath` containment and `DestructivePath` destructive-path guards
- Add `Server#teardown`: conditional stop, `Remove-VM`, differencing-parent-safe VHD removal, and fog-owned `FolderProof` directory verification that refuses junctions, symlinks, hidden entries, CSV roots, and foreign VM configs before anything mutates
- Add `get_vm_display_summary` and `Server#load_display_summary!` for a single-shell VM summary read
- Fix WinRM shell lifecycle and performance: lazy host and PowerShell version discovery, `SHELL_SETTINGS` inlined into the first script per shell, thread-safe `Winrm#close`, and no redundant `$?` probe once the exit code is non-zero
- Make `Compute#supports_clusters?` tri-state (`true` / `false` / `nil` on transient failure) so a transport flap is not memoized as a permanent refusal
- Add `ssl_verify` and `ca_trust_path` TLS configuration and strict host-input validation
- Fix Ruby 3.4 `caller_locations` label compatibility in the `Mock` and `Shared` helpers
- Scope cluster cmdlet `$WarningPreference` inside child script blocks so warnings do not leak across reused shells
- Synchronize cluster DVD media writes with `Update-ClusterVirtualMachineConfiguration -VMId`, scope their warnings, and prove every media write with a re-read on `attach_vm_boot_dvd`, `set_vm_dvd_drive`, and `eject_vm_dvd_drive` (an eject proves an empty path)
- Fix Gen-1 BIOS boot order through `Get-VMBios`/`Set-VMBios` `-StartupOrder`
- Resolve both `virtualMachineId` and `vm_id` in the cluster role-read validator so the parser tracks the key the script emits
- Cache endpoint self-report identity and unfiltered `get_cluster` listings in a process-scoped TTL cache (keyed by scheme/host/port/auth) with `clear_host_identity_cache!`, and fix the `Major;Minor` self-report probe
- Compose `convert_vm_network_adapter` from `NetworkAdapter#update` on legacy-to-synthetic transitions, carrying VLAN and security settings and retiring the stale adapter id via `merge_attributes`
- **Breaking:** require an endpoint at construction. `Fog::Compute.new(:hyperv)` with neither `hyperv_endpoint` nor `hyperv_host` now raises `Fog::Hyperv::Errors::InvalidHostInput` instead of building a client that crashes on a nil URI when first used, and `endpoint_for` no longer falls back to a hardcoded `http://<host>:5985` listener
- **Breaking:** remove the request surface nothing shipped consumes: `suspend_vm`/`resume_vm`/`save_vm`/`update_vm` with their `Server#suspend`/`#resume`/`#hibernate`/`#update_version` readers (Foreman's power control maps only to start/stop/reboot/reset), the superseded `get_vm_group` and `get_vm_host_cluster` reads (the cluster-role compounds replaced them), the unreachable `Vhd#optimize`/`optimize_vhd` chain, `Server#public_ip_address(es)`, `Server#build_config_path`, `Vhd#unc_path`, `NetworkAdapter#switch`/`#switch=`, `Server#tpm_enabled=`, `Compute#local?`, `Shared#requires_version` and `Errors::VersionError`, and the `Shared#version` placeholder. `Shared#requires`/`#requires_one` and `Server#tpm_enabled` (reader) are unchanged
- Fix `hypervtimespan` parsing for uptimes over 24 hours: `1.02:03:04` was read as decimal hours (~3,856 s instead of 93,784 s); the setter now matches an explicit `d.hh:mm:ss(.fraction)` shape, and `nil` answers `nil` in both the timespan and datetime setters instead of raising
- Give `Security` a truthful identity — the attached VM's id, not `Object#hash` — so `persisted?` answers the truth the `@old` snapshot keys off; TPM writes name the node the way `set_vm_security` does, and a TPM-only save re-anchors `old.tpm_enabled` so `dirty?` answers false and a second save issues no wire calls
- Make `Vhd#destroy` tolerate vm-less VHDs (the collection path binds no vm): an orphan disk never cleans its folder, and the verdict path runs as usual
- Unify `Fog::Hyperv::GUID` to one version-free shape (deliberately unanchored — consumers interpolate it mid-regex) and add the anchored `GUID_SHAPE`; collection id-vs-name discrimination accepts a non-v4 GUID as an id instead of silently misrouting it to a name filter
- Split the oversized model and transport files into single-responsibility files with no behavior change: `Server` keeps its schema and lifecycle while the batched display read, the removal family, the path/composition joins, the cluster questions, and the wire enums move to their own files (the enums stay ON `Server` — the public constant namespace does not move); the WinRM transport splits into connection composition (`WinrmConnection`), the endpoint self-report (`WinrmIdentity` — `HOST_IDENTITY_TTL`, the process-scoped store, and `clear_host_identity_cache!` ride it), and the reusable-shell registry (`WinrmShell` — `SHELL_SETTINGS` rides it); the cluster-role write surfaces split into `ClusterRoleFailback` and `ClusterRoleOwners` while the role-read guards stay on `ClusterRole`
- Add the SCVMM management mode: `hyperv_management_mode` (`:direct` default, `:scvmm`), `hyperv_scvmm_server` (default `localhost`), and `hyperv_scvmm_port` (default 8100, the VMM service port) options with refuse-don't-repair validations, and the `scvmm?` predicate on Real and Mock
- Add the SCVMM transport seam: an isolated-scriptblock `VirtualMachineManager` preamble (one-time module import and one cached `Get-SCVMMServer` connection per reused shell, `SilentlyContinue` preferences scoped inside the block, zero `Add-Type` for WDAC / Constrained Language Mode hosts) under a sentinel answer protocol — `FOG_SCVMM_NOT_FOUND` raises `Fog::Errors::NotFound`, refusals raise the new `Errors::OperationRefused`, and transport failures cross as structured errors, never bare `RuntimeError`s
- Add `get_scvmm_server_info` (the SCVMM-mode connection probe: connectivity plus product version) and the batched `get_scvmm_fabric` read — all fifteen contract sections (server, clusters, hosts, host groups, clouds, storage classifications, CSVs, VM networks, VM subnets, logical switches, port classifications, MAC pools, IP pools, VM templates, hardware profiles) in ONE shell with an optional `sections:` filter, clusters and CSVs sharing one `Get-SCVMHostCluster` read — plus RFC 2606/5737 mock fixtures
- Add the fog-side VM lookup snippet resolving EITHER the Hyper-V `VMId` or the SCVMM `ID` (the identity rule that keeps direct-mode bootdisk `vm_id`s and in-flight `scvmm_id`s both findable)
- Route `valid?` through `get_scvmm_server_info` and `supports_clusters?` through `Get-SCVMHostCluster` in SCVMM mode, preserving the exact tri-state contract (an answered-empty list is a confident no; a transport failure answers `nil` unmemorized); direct-mode paths are untouched
- Add the SCVMM VM lifecycle requests: `get_scvmm_vm` (one-shell listing + the dual-identity lookup matching either the Hyper-V `VMId` or the SCVMM `ID`, a miss raising `Fog::Errors::NotFound`), `get_scvmm_vm_display_summary` (the compound show: mapped VM row + SCVMM NICs + disk drives + DVD drives + checkpoint count, one shell), `set_scvmm_vm` (the named changes splatted, the answer a re-resolved mapped row), `remove_scvmm_vm` (the checkpoint guard refusing before any mutation, a running machine stopped first, the VHD opt-in), `start_/stop_/restart_scvmm_vm` (the power verbs; `turn_off:` forcing the hard power-off), `refresh_scvmm_vm` (`Read-SCVirtualMachine` after a direct node mutation), and `get_scvmm_job` (the Dynflow poll's job read)
- Add `new_scvmm_vm`, the compound create branched over the probe's eleven parameter sets: the template clone carries all four of `-Name`/`-VMTemplate`/`-VMHost`/`-Path`, host-deployed sets mandatory `-VMHost`/`-Path`, library-stored rides `-LibraryServer`/`-SharePath`, a blank host under a named cloud/host group runs the `Get-SCVMHostRating` pre-step that resolves the host first; `-JobGroup` children (NICs, DVD, disks, hardware profile) compose under ONE GUID just before the VM, the create rides `-RunAsynchronously -JobVariable`, and the bounded sync poll answers `{vm, job, completed}` — `completed: false` is the `ScvmmJobWait` handoff
- Add the SCVMM NIC + pool requests: `add/set/remove_scvmm_vm_network_adapter` (the probe's VM set, named parameters only), `grant_scvmm_mac_address` (the post-create `Grant-SCMACAddress` coupling — the grant targets an ALREADY-CREATED adapter), `grant_scvmm_ip_address` (the Foreman-IP-first grant: a named address rides `-IPAddress`, an absent one lets the pool auto-allocate), and `revoke_scvmm_ip_address`
- Add the SCVMM disk requests: `add/remove/expand_scvmm_vm_hard_disk_drive` — the expansion resolves the drive's own underlying hard disk by its path before the size write, and a drive whose disk cannot be resolved is refused rather than guessed at
- Move the request declarations to `compute/request_declarations.rb` (one ordered name list generated into the service) so the SCVMM surface joins without pushing `compute.rb` past the per-file line cap; the registration gate still audits disk-vs-declared in both directions
- Split the oversized model files with no behavior change: the NetworkAdapter convert compound (`convert_shape`, `build_changelist`, `save_switch`, and the carried-intent constant) moves to `network_adapter_convert.rb`, and the SCVMM fabric schema plus CRUD dispatch move to `network_adapter_scvmm.rb`
- Add the SCVMM model dispatch: `Server` carries `scvmm_id`, `cloud_id`, `cloud_name`, `host_group_id`, `host_cluster_name`, `scvmm_job_id`, and `scvmm_status`; `NetworkAdapter` carries the SCVMM fabric attributes (`vm_network_id`/`vm_network_name`/`vm_network_isolation_type`, `vm_subnet_id`/`vm_subnet_name`, `logical_switch_id`/`logical_switch_name`, `port_classification_id`/`port_classification_name`, `mac_address_type`/`mac_address_pool_id`, `ipv4_address_type`/`ipv4_address_pool_id`/`ipv4_addresses`, `ipv6_address_type`/`ipv6_address_pool_id`/`ipv6_addresses`, `vlan_enabled`/`vlan_id`); lifecycle, display, and NIC CRUD dispatch on `service.scvmm?` to the requests above — every direct-mode path stays byte-identical
- Add RFC 2606/5737 provisional mock fixtures for every declared SCVMM request (re-capture against the live server, names kept), and extend the frozen wire-budget ceilings: the listing/lookup/show read and every lifecycle/NIC/pool/disk op at one shell, the compound create at the contract's two
- Fix the SCVMM create seam against the measured live surface: the create answers IMMEDIATELY with `{vm, job, completed}` (the bounded create-poll was disproved live — `completed: false` is the `ScvmmJobWait` handoff, not a wait); the NIC children ride the JobGroup parameter set WITHOUT `-VMHost` (the VMHost set mandates `-LogicalSwitch` and NREs without it); synthetic adapters are declared `-Synthetic`; the job-status comparison rides the cmdlet's terminal vocabulary enum; and every object the wire names is resolved as its typed object, not its string form
- Add `edit_scvmm_vm_devices`: every adapter and disk change of one machine edit in ONE script. Every lookup runs before the first change, removals run before changes and additions, and the first failed step stops the rest; the answer is always the steps, the MAC address each adapter row wrote, and `completed`
- Fix `revoke_scvmm_ip_address`, which SCVMM always refused: it now finds the address through the adapter and gives `-ReturnToPool` a value
- Wire-fix the SCVMM pool family to the measured live surface: `grant_scvmm_ip_address` composes `Grant-SCIPAddress -StaticIPAddressPool -GrantToObjectType VirtualNetworkAdapter -GrantToObjectID` (the named address still rides `-IPAddress`; Foreman-IP-first unchanged); `revoke_scvmm_ip_address` resolves the allocation by address scoped to the adapter (`Get-SCIPAddress`) and returns it (`Revoke-SCIPAddress -AllocatedIPAddress -ReturnToPool -Force`); the create-time NIC child and the NIC reference family drop the dead pool parameters (the measured JobGroup set has none — the pools ride the post-create grants). The Ruby interface does not move — same requests, kwargs, and returns
- Guard the SCVMM create against a duplicate name BEFORE any mutation: an existing machine of that name refuses with `Errors::OperationRefused`, and the new machine resolves from the job's result id (the name fallback stays guarded) — a same-name create can never bind the wrong existing VM
- Rework the SCVMM disk verbs to the measured parameter sets: the disk add carries per-controller bus/lun validation, the SCSI-default controller switch, the mandatory dynamic flag, the MB size, and the validated `.vhdx`/`.vhd` file name (the invented `-VMHost`/`-Size`/`-ControllerType`/`-Name` composition rides no measured set); the expand rides `Expand-SCVirtualDiskDrive` with the drive object and the whole-GiB target — a shrink refuses against the drive's own virtual hard disk, and the cmdlet carries no server parameter
- Harden the SCVMM seam's remaining refusals and reads: strict `secure_boot_enabled` on create and edit; every JobGroup child captures under `$null =` so a stray object cannot corrupt the JSON answer; the duplicate-name and duplicate-guid guards name themselves; the job read's SilentlyContinue scoping; and the SCVMM-mode probes that fail stay nil-unmemorized
- Add the static-MAC machinery to the create: an in-script normalized-hex MAC picker walks each pool's live range from a deterministic seed, joining the taken set per pick (a second NIC never collides with the first; hyphenated, colon-form, and bare-hex taken forms all count); exhausted or inverted ranges refuse before any child composes; explicit `mac_address:` rows ride the static form; and the answer carries `chosen_macs` (the index, the settled address, and the pool that granted it)
- Add the two direct-mode fan-out reads: `get_scvmm_vm_states` (every machine's ids and state in one shell — the status source never pays one read per machine) and `get_scvmm_vm_network_adapters` (every machine's adapter MACs, both identity shapes per row)
- Surface the job's failure detail: `get_scvmm_job` answers `progress`, `error_code`, `error_message`, and `recommended_action` (the measured `ErrorInfo` shape first, the flat fields as fallback, each guarded and capped)
- Route the cached SCVMM id first: a machine whose `scvmm_id` is already known is asked about under the indexed `-ID` lookup before the full scan, and the hint forwards on every VM-targeted request including the power verbs; a stale hint falls back to the scan and a non-GUID hint never rides
- Add the `guest_os_profiles` fabric section (identity and operating-system name only — never passwords, keys, or answer files: the zero-secrets bound is wire-pinned) and the create's `guest_os_profile:`/`computer_name:` kwargs, each resolving to its typed object before the create composes
- Add `finish_scvmm_vm`, the idempotent one-script post-create finisher: it pairs the requested adapter rows to the live ones by normalized MAC (a macless row pairs with the unclaimed remainder by order), settles static MACs and pool grants (an address the pool already lists skips its grant — a retry never double-grants), pins leftover template adapters through the picker, applies VLANs, grants IPv4 then IPv6 (a named address only when the family does not hold it), assigns the cloud, applies the post-create settings (dynamic memory, HA, ordered preferred owners), re-reads and verifies every settled fact, and starts only when nothing failed; the answer is ALWAYS the ledger JSON — a failed step records its message and halts the rest, never throwing across the seam
- Add the create's memory/HA/owner/TPM settings: dynamic memory bounds and HA ride the create's kwargs; preferred owners resolve to the cluster's ordered node list (failover priority kept verbatim, never a sort) and apply only while the machine is Off; a virtual TPM refuses its true form naming the capability (no wire parameter exists on any New/Set set — Hyper-V Manager's TPM toggle has no cmdlet equivalent), and the false form is a no-op so a rollback replay succeeds
- Place a blank-path create automatically: the rated branch rides the rating's host object, the explicit branch resolves the named host, then the cluster's largest-free CSV with room for the need (requested disk bytes plus startup memory), else the first VM path whose backing volume fits; no fit refuses, naming the need and the largest free space
- Add `new_vm_compound`, the direct-mode compound create in ONE script: `New-VM` → `Set-VM` (the dynamic-memory switches) → Gen-2 firmware and TPM → adapters (static MACs, VLANs) → VHD create and attach → the optional clustered role with its failback setting → the optional start; every validation refuses before a single wire byte moves, and a mid-script failure answers the structured `FOG_ERROR` naming the failing step and the created machine's id, so the caller rolls back without guessing
- Fuse the teardown's folder proof into the delete's own script: the reparse-safe walk runs after the unregister and the disk sweep, right before the folder delete — nothing can plant a junction between proof and delete — while the containment legs (last-segment, root) still refuse before any wire
- Extend the display summary with the last two legs: each adapter's own VLAN row (stamped with the adapter it was read from) and the Gen-2 security row, both hydrated into the model's associations so `nic.vlan_setting` and `vm.security` make zero extra reads; a failed leg rides nil and the lazy read serves it
- Add `get_vm_states` (every machine's id and state in one projected shell, the wire integer mapped through the model's own enum) and `reusable?` (the warm-pool reuse gate: no call in flight, no error escaped unrecovered, not closed)
- Let the clustered role read skip the owner round trip on request: `get_cluster_virtual_machine_role(include_owners: false)` never asks `Get-ClusterOwnerNode` per group and answers `nil` owners, meaning unknown
- Add the checkpoint pairs: `get_vm_checkpoints`/`remove_vm_checkpoint` (direct) and `get_scvmm_vm_checkpoints`/`remove_scvmm_vm_checkpoint` (SCVMM); timestamps project as round-trip ISO strings, and a miss names itself (the direct verdict raises, the SCVMM sentinel raises `Fog::Errors::NotFound`)

## v0.2.0 2026-06-11

- Add support for managing integration services
- Fix modification of Firmware
- Remove empty VHD directory on destroy
- Fix detection of empty key protector
- Remove VM-specific config directory on destroy

## v0.1.1 2026-05-22

- Add support for Ruby 3.0

## v0.1.0 2026-05-21

- Major rewrite of the codebase, moving to handling objects by GUID as far as possible
- Add support for renaming of VMs, NICs, and Switches
- Add support for optimizing and resizing VHDs
- Improve support for VLAN configuration on NICs
- Extract more useful metadata from Hyper-V objects

## v0.0.9 2018-05-15

- Add support for Fog-Core v2.0+

## v0.0.8 2018-04-06

- Fix issues due to a lost `to_s` call
- Fix enum handling
- Improve Ruby 2.4 support
- Add support for baking PS option maps in commands
- Default to using the cluster if one, and only one, is available
- Support adding legacy network adapters

## v0.0.7 2018-01-22

- Add a temporary VM-wide VLAN assignment method
- Add the missing SetVM-NetworkAdapterVlan file

## v0.0.6 2018-01-15

- Ensure that computer and cluster names are always present in collections
- Allow caching direct assignment of computer/cluster
- More enum fixes to standardise key and value types
- Add a check for cluster support
- Make sure to not pass along internal variables to the PSRemoting shell

## v0.0.5 2017-11-14

- Remove lefover debugging outputs

## v0.0.4 2017-11-14

- Adds support for the Kerberos transport
- Implements a first prototype for multi-hop when not using Kerberos/CredSSP
- Fixes issues in the saving of a few models
- Fixes a major issue when a VM ends up in a state with a large numerical value
  - An issue in the enum code made input validity checking unable to differentiate between hashes and arrays

## v0.0.3 2017-08-30

- Fixes handling of BIOS/Firmware
- Skips unnecessary Hyper-V calls when checking dirty status
- Adds some possible interface improvements when dealing with clusters

## v0.0.2 2017-08-28

- Reduces `fog-core` dependency to 1.42
- Disables `status` attribute for network adapters, due to Hyper-V 6.3 issues

## v0.0.1 2017-08-25

- Initial release
