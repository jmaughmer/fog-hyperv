# frozen_string_literal: true

# WinRM shell-count budgets — Rails assert_queries-style wire budget
# helper. Performance regressions shipped silently because tests asserted
# correctness but never wire call counts (ListingPipeline's ~45 s standalone
# vms, destroy_vm's 1 + 2D uncached Get-ClusterSharedVolume reads, Server#security
# opening 4 shells, the 150–180 RTT New Host form).
#
# A client counted by this helper must record shell/run_cmd/run_wql calls —
# wrap the transport spy in tests so client.recorded_shells / recorded_wql
# exist (Fog.mock! spies or the OfflineClient/RecordingClient doubles, promoted
# to test/support so they stop being copy-pasted per test file).
module WinRmBudgetHelper
  def assert_max_winrm_calls(client, max_shells:, max_wql: 2)
    before_shells = client.recorded_shells.size
    before_wql = client.recorded_wql.size
    result = yield
    used_shells = client.recorded_shells.size - before_shells
    used_wql = client.recorded_wql.size - before_wql

    assert_operator used_shells, :<=, max_shells,
                    "WinRM shell budget exceeded: #{used_shells} > #{max_shells}"
    assert_operator used_wql, :<=, max_wql,
                    "WQL budget exceeded: #{used_wql} > #{max_wql}"
    result
  end

  # Frozen ceilings — widen only with a documented WAN budget note:
  #   standalone vms                    <= 1 shell
  #   available_storage_domains (warm)   = 0 shells
  #   DvdDrive#update                    = 1 shell
  #   Vhd#destroy                        = 1 shell, O(1) CSV reads (not O(disks))
  #   Server#tpm_enabled=               <= 2 shells
  #   destroy_vm cluster reads           constant (no 1 + 2D pattern)
  #   SCVMM server probe                 = 1 shell (no per-section fan-out)
  #   SCVMM fabric cold read             = 1 shell (all 15 sections in ONE script)
  #   SCVMM fabric warm read             = 0 shells — the PLUGIN's fabric cache
  #     (ShortLivedCache, Phase 3) answers the warm read; fog re-reads cold by
  #     design, so this ceiling is consumed on the plugin side like
  #     available_storage_domains_warm above.
  #   SCVMM vm listing/lookup/show       = 1 shell each (no per-node fan-out)
  #   SCVMM compound create              = 2 shells — the contract's 1–2; the
  #     implementation rides ONE (children + create + bounded in-script poll +
  #     final read share the script), the ceiling declares the contract's room.
  #   SCVMM lifecycle/NIC/pool/disk ops  = 1 shell each (verb + resolve + read)
  BUDGETS = {
    vms_standalone: { max_shells: 1 },
    available_storage_domains_warm: { max_shells: 0 },
    dvd_drive_update: { max_shells: 1 },
    vhd_destroy: { max_shells: 1 },
    tpm_enabled_write: { max_shells: 2 },
    scvmm_server_info: { max_shells: 1 },
    scvmm_fabric_cold: { max_shells: 1 },
    scvmm_fabric_warm: { max_shells: 0 },
    scvmm_vm_lookup: { max_shells: 1 },
    scvmm_vm_display_summary: { max_shells: 1 },
    scvmm_vm_states: { max_shells: 1 },
    scvmm_vm_adapters: { max_shells: 1 },
    scvmm_new_vm: { max_shells: 2 },
    scvmm_vm_verbs: { max_shells: 1 },
    scvmm_nic_requests: { max_shells: 1 },
    scvmm_pool_grants: { max_shells: 1 },
    scvmm_disk_requests: { max_shells: 1 }
  }.freeze
end
