## v0.3.0

### Upgrade notes

- **Breaking:** the certificate of an `https` endpoint is checked. Set
  `hyperv_ca_trust_path` for a private CA, or `hyperv_ssl_verify: false` to turn the
  check off.
- **Breaking:** `Fog::Compute.new` needs `hyperv_endpoint` or `hyperv_host`. It raises
  `Fog::Hyperv::Errors::InvalidHostInput` without them.
- **Breaking:** `Server#suspend`, `#resume`, `#hibernate`, `#update_version`,
  `#public_ip_address`, `#public_ip_addresses`, `#build_config_path` and `#tpm_enabled=`
  are removed. Use `Server#security` to change the TPM.
- **Breaking:** `NetworkAdapter#switch` and `#switch=`, `Compute#local?` and
  `Errors::VersionError` are removed.
- **Breaking:** the requests `suspend_vm`, `resume_vm`, `save_vm`, `update_vm`,
  `rename_vm`, `optimize_vhd`, `get_vm_group`, `get_vm_host_cluster` and `get_vm_host_sbt`
  are removed.
- `Server#reboot` restarts the operating system. Use `Server#reset` to cut the power.
- `supports_clusters?` answers `nil` when the host could not be asked.
- Other cluster nodes are reached with the scheme, port and path of the endpoint, and no
  longer always with `http` on port 5985.

### Added

- SCVMM mode (`hyperv_management_mode: :scvmm`): list, create, change, power and delete
  machines through an SCVMM server, with their adapters, disks and checkpoints.
- `get_scvmm_fabric`, which reads clouds, host groups, networks, address pools and
  templates in one request.
- Failover clusters: models for nodes, shared volumes and machine roles, with owners and
  automatic failback.
- Kerberos service names and client certificates (`hyperv_service`, `hyperv_client_cert`,
  `hyperv_client_key`, `hyperv_key_pass`).
- Timeouts and retries for slow connections (`hyperv_operation_timeout`,
  `hyperv_receive_timeout`, `hyperv_retry_limit`, `hyperv_retry_delay`).
- `fetch_url_to_path`, which downloads a file to the host, resumes after an interruption
  and checks its SHA-256 sum.
- Requests to attach and eject a boot DVD, to turn a legacy adapter into a synthetic one,
  and to list and remove checkpoints.
- `new_vm_compound`, which creates a machine with its adapters and disks in one request.
- `get_vm_display_summary` and `get_vm_states`, which read a whole machine, or the state
  of every machine, in one request.

### Changed

- Host names, endpoints and paths are checked before they are used.
- `Server#destroy` and `Vhd#destroy` delete a folder only when it belongs to the machine.
  They never delete a volume root or follow a link to another folder.
- Passwords, download addresses and key protectors stay out of logs and errors.
- One client can be used by several threads.

### Fixed

- Depend on the `logging` gem. The connection failed when it was not installed.
- Read an uptime of more than 24 hours correctly.
- Change the TPM of a machine on another cluster node on that node.
- Remove a disk that is not attached to a machine.
- Find a machine by an ID that is not a version 4 GUID.
- Read a disk whose path contains `[` or `]`.
- Raise `Errors::ServiceError` when a command prints something that is not JSON.
- Work with the method names that Ruby 3.4 reports.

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
