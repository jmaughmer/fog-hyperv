# frozen_string_literal: true

require 'test_helper'
require 'fog/hyperv/compute/requests/get_scvmm_vm'
require 'fog/hyperv/compute/requests/get_scvmm_vm_display_summary'
require 'fog/hyperv/compute/requests/new_scvmm_vm'
require 'fog/hyperv/compute/requests/set_scvmm_vm'
require 'fog/hyperv/compute/requests/remove_scvmm_vm'
require 'fog/hyperv/compute/requests/start_scvmm_vm'
require 'fog/hyperv/compute/requests/stop_scvmm_vm'
require 'fog/hyperv/compute/requests/restart_scvmm_vm'
require 'fog/hyperv/compute/requests/refresh_scvmm_vm'
require 'fog/hyperv/compute/requests/get_scvmm_job'
require_relative '../../support/recording_client'
require_relative '../../support/winrm_budget_helper'

# The VM lifecycle requests' contract: the D3 lookup (either GUID, one shell,
# a miss as NotFound), the compound show read, the eleven-set create branching
# with the -JobGroup child composition and the immediate handoff answer, the
# edit/power/refresh verbs, and the job read — every op at its declared shell
# budget on the recording client, every interpolated value PsQuote-quoted,
# zero Add-Type in every composed script.
class UnitScvmmVmLifecycleTest < Minitest::Test
  include WinRmBudgetHelper

  VM_ID = '416e49fd-28dd-413c-9743-aa3e69e4807d'
  SCVMM_ID = '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709'
  STORED_ID = '8fb4c5d6-e7f8-4091-a2b3-c4d5e6f70820'

  def setup
    @client = TestSupport::RecordingClient.new(
      hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test',
      hyperv_management_mode: :scvmm
    )
  end

  def answer(json)
    @client.exec_answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(json, '', 0)
  end

  def script_of(call)
    call[1]
  end

  def last_script
    script_of(@client.recorded_shells.last)
  end

  # --- the D3 lookup: either GUID, one shell, a miss as NotFound --------------

  def test_a_named_lookup_costs_one_shell_and_matches_either_guid
    answer("{\"vm\": {\"VMId\": \"#{VM_ID}\", \"ID\": \"#{SCVMM_ID}\", \"Name\": \"mockvm1\", \"Status\": \"Running\"}}")

    row = assert_max_winrm_calls(@client, **WinRmBudgetHelper::BUDGETS[:scvmm_vm_lookup]) do
      @client.get_scvmm_vm(id: SCVMM_ID)
    end

    assert_equal 1, @client.recorded_shells.size
    assert_equal VM_ID, row[:id], 'the Hyper-V VMId IS the model identity'
    assert_equal SCVMM_ID, row[:scvmm_id]
    assert_equal :Running, row[:state]
    script = last_script

    assert_includes script, '$_.VMId -eq'
    assert_includes script, '$_.ID -eq'
    refute_includes script, 'Add-Type'
  end

  def test_a_miss_raises_not_found_through_the_sentinel
    answer('{"fog_error": "FOG_SCVMM_NOT_FOUND", "message": "no virtual machine matches nobody"}')

    error = assert_raises(Fog::Errors::NotFound) { @client.get_scvmm_vm(id: 'nobody') }
    assert_includes error.message, 'nobody'
  end

  def test_the_listing_costs_one_shell_and_maps_every_row
    answer(<<~JSON)
      {"vms": [{"VMId": "#{VM_ID}", "ID": "#{SCVMM_ID}", "Name": "mockvm1", "Memory": 4096,
      "CPUCount": 2, "Generation": 2, "Status": "Running"},
      {"VMId": null, "ID": "#{STORED_ID}", "Name": "mock-stored-vm", "Status": "OK"}]}
    JSON

    rows = assert_max_winrm_calls(@client, **WinRmBudgetHelper::BUDGETS[:scvmm_vm_lookup]) do
      @client.get_scvmm_vm
    end

    assert_equal 2, rows.size, 'the listing answers every machine, no truncation'
    assert_equal 4096 * 1_048_576, rows.first[:memory_startup], 'Memory is MB; the model carries bytes'
    assert_equal 2, rows.first[:processor_count]
    assert_equal :UEFI, rows.first[:generation]
    assert_nil rows.last[:id], 'a library-stored machine has no VMId until placement'
    assert_equal STORED_ID, rows.last[:scvmm_id]
    assert_nil rows.last[:state], 'a status the map cannot name degrades, never crashes'
  end

  def test_an_scvmm_id_alone_answers_one_machine
    answer(%({"vm": {"VMId": null, "ID": "#{STORED_ID}", "Name": "mock-stored-vm", "Status": "OK"}}))

    row = @client.get_scvmm_vm(scvmm_id: STORED_ID)

    assert_kind_of Hash, row, 'the full listing would be merged into one model'
    assert_equal STORED_ID, row[:scvmm_id]
    assert_includes last_script, "-ID '#{STORED_ID}'"
  end

  # --- the compound show read --------------------------------------------------

  def test_the_display_summary_costs_one_shell_and_answers_every_section
    answer(<<~JSON)
      {"vm": {"VMId": "#{VM_ID}", "ID": "#{SCVMM_ID}", "Name": "mockvm1", "Status": "Running"},
      "network_adapters": [{"Id": "a1"}], "hard_drives": [], "dvd_drives": [], "checkpoints_count": 0}
    JSON

    reply = assert_max_winrm_calls(@client, **WinRmBudgetHelper::BUDGETS[:scvmm_vm_display_summary]) do
      @client.get_scvmm_vm_display_summary(id: VM_ID)
    end

    assert_equal VM_ID, reply[:vm][:id], 'the vm section is mapped at the seam'
    # The adapter row crosses the normalizer at the seam: an address list the
    # wire did not answer still promises the contract's array.
    assert_equal [{ id: 'a1', ipv4_addresses: [], ipv6_addresses: [] }], reply[:network_adapters]
    assert_equal 0, reply[:checkpoints_count]
    script = last_script

    %w[Get-SCVirtualNetworkAdapter Get-SCVirtualDiskDrive Get-SCVirtualDVDDrive Get-SCVMCheckpoint].each do |cmdlet|
      assert_includes script, cmdlet
    end
    refute_includes script, 'Add-Type'
  end

  # --- the compound create: branching, JobGroup children, the immediate handoff answer ---

  def test_a_blank_name_is_refused_before_any_wire
    error = assert_raises(ArgumentError) { @client.new_scvmm_vm(name: '  ') }
    assert_includes error.message, 'name'
    assert_empty @client.recorded_shells
  end

  def test_a_blank_create_rides_tpm_when_generation_2_is_named
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(name: 'tpm-vm', vm_host: 'node1.example.com', path: 'C:\\VMs',
                         generation: 2, tpm_enabled: true)

    assert_includes last_script, '-TPMEnabled $true'
    assert_includes last_script, 'Get-Command New-SCVirtualMachine'
  end

  def test_tpm_true_requires_generation_2_before_any_wire
    error = assert_raises(ArgumentError) do
      @client.new_scvmm_vm(name: 'tpm-vm', vm_host: 'node1.example.com', path: 'C:\\VMs',
                           generation: 1, tpm_enabled: true)
    end

    assert_includes error.message, 'generation 2'
    assert_empty @client.recorded_shells
  end

  def test_a_blank_create_with_tpm_false_emits_no_tpm_argument
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(name: 'tpm-off', vm_host: 'node1.example.com', path: 'C:\\VMs', tpm_enabled: false)

    refute_includes last_script, '-TPMEnabled', 'a blank create cannot turn an inherited TPM off'
    refute_includes last_script, 'Get-Command New-SCVirtualMachine', 'no guard is needed when nothing rides'
  end

  def test_a_template_clone_rides_tpm_false_and_guards_its_generation
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(name: 'clone', vm_template: 'lab-golden-template',
                         vm_host: 'node1.example.com', path: 'C:\\VMs', tpm_enabled: false)

    assert_includes last_script, '-TPMEnabled $false', 'a clone can turn the inherited TPM off'
    assert_includes last_script, 'Get-Command New-SCVirtualMachine'

    answer('{"vm": null, "job": null, "completed": false}')
    @client.new_scvmm_vm(name: 'clone', vm_template: 'lab-golden-template',
                         vm_host: 'node1.example.com', path: 'C:\\VMs', tpm_enabled: true)

    assert_includes last_script, '-TPMEnabled $true'
    assert_includes last_script, '$fogTemplate.Generation -ne 2',
                    'a Gen 1 template refuses the TPM request before the create'
    assert_includes last_script, 'Fog-ScvmmSentinel'
  end

  def test_the_edit_refuses_tpm_while_the_machine_runs
    answer('{"vm": null}')

    @client.set_scvmm_vm(id: VM_ID, tpm_enabled: true)

    assert_includes last_script, 'require the machine Off', 'the TPM edit rides the off-settings guard'
    assert_includes last_script, 'Fog-ScvmmSentinel'
  end

  def test_the_scvmm_guard_answers_a_refusal_not_a_service_error
    answer('{"fog_error": "FOG_SCVMM_REFUSED", "message": "TPM is not supported by Set-SCVirtualMachine on this SCVMM server"}')

    error = assert_raises(Fog::Hyperv::Errors::OperationRefused) { @client.set_scvmm_vm(id: VM_ID, tpm_enabled: true) }
    assert_includes error.message, 'not supported'
  end

  def test_a_template_clone_missing_host_is_refused_naming_it
    error = assert_raises(ArgumentError) do
      @client.new_scvmm_vm(name: 'clone', vm_template: 'lab-golden-template', path: 'C:\\VMs')
    end
    assert_includes error.message, 'vm_host'
    assert_empty @client.recorded_shells, 'the refusal costs no wire'
  end

  def test_a_template_clone_missing_path_auto_places_from_the_resolved_host
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(name: 'clone', vm_template: 'lab-golden-template', vm_host: 'node1.example.com')
    script = last_script

    assert_includes script, '$fogTarget = Get-SCVMHost', 'the blank path resolves the live host first'
    assert_includes script, '$fogPath', 'the auto-selected path rides the create and the answer'
    assert_includes script, 'placement_path', 'the answer carries the placement'
    assert_includes script, '-Path $fogPath', 'the create rides the auto path, not a literal'
  end

  # --- the auto-placement branches ----------------------------------------------

  def test_the_blank_path_composes_the_volume_selection_and_the_named_refusal
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(name: 'vm', vm_host: 'node1.example.com', memory: 2048)
    script = last_script

    assert_includes script, '$fogNeed = [uint64]2147483648', 'the need is the startup memory in bytes'
    assert_includes script, '$fogTarget.HostCluster.SharedVolumes', 'the clustered branch picks the CSV'
    assert_includes script, 'Sort-Object FreeSpace -Descending', 'the largest free volume wins'
    assert_includes script, '$fogTarget.VMPaths', 'the standalone branch walks the VM paths'
    assert_includes script, '$fogTarget.DiskVolumes', 'each path needs its backing volume to fit'
    assert_includes script, 'no volume on host', 'the no-fit refusal names the host'
    assert_includes script, 'the largest free volume holds', 'and the largest free space'
  end

  # --- the guest OS profile create: the profile + computer name, template-only --

  def test_the_template_create_resolves_the_guest_os_profile
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(name: 'img', vm_template: 'lab-golden-template', vm_host: 'node1.example.com',
                         path: 'C:\\VMs', guest_os_profile: 'win2022', computer_name: 'img-01')
    script = last_script

    assert_includes script, 'Get-SCGuestOSProfile'
    assert_includes script, '$fogGuestProfile = Get-SCGuestOSProfile', 'the profile resolves to its typed object'
    assert_includes script, '-GuestOSProfile $fogGuestProfile'
    assert_includes script, "-ComputerName 'img-01'"
  end

  def test_the_blank_create_refuses_the_guest_os_profile_pair
    error = assert_raises(ArgumentError) do
      @client.new_scvmm_vm(name: 'blank', vm_host: 'node1.example.com', path: 'C:\\VMs',
                           guest_os_profile: 'win2022')
    end
    assert_includes error.message, 'template set only'
    assert_empty @client.recorded_shells, 'the refusal costs no wire'
  end

  # --- the create's memory-setting kwargs: they ride, HA does not --------------

  def test_the_create_rides_the_dynamic_memory_settings
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(name: 'vm', vm_host: 'node1.example.com', path: 'C:\\VMs',
                         dynamic_memory_enabled: true, memory_minimum: 512, memory_maximum: 8192)
    script = last_script

    assert_includes script, '-DynamicMemoryEnabled $true'
    assert_includes script, '-DynamicMemoryMinimumMB 512'
    assert_includes script, '-DynamicMemoryMaximumMB 8192'
  end

  def test_the_create_drops_the_bounds_when_dynamic_memory_is_off
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(name: 'vm', vm_host: 'node1.example.com', path: 'C:\\VMs',
                         dynamic_memory_enabled: false, memory_minimum: 512, memory_maximum: 8192)
    script = last_script

    assert_includes script, '-DynamicMemoryEnabled $false'
    refute_includes script, '-DynamicMemoryMinimumMB'
    refute_includes script, '-DynamicMemoryMaximumMB'
  end

  def test_the_create_drops_the_bounds_when_dynamic_memory_is_unnamed
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(name: 'vm', vm_host: 'node1.example.com', path: 'C:\\VMs',
                         memory_minimum: 512, memory_maximum: 8192)
    script = last_script

    refute_includes script, '-DynamicMemoryEnabled'
    refute_includes script, '-DynamicMemoryMinimumMB'
    refute_includes script, '-DynamicMemoryMaximumMB'
  end

  def test_a_blank_host_with_neither_scope_is_refused
    error = assert_raises(ArgumentError) do
      @client.new_scvmm_vm(name: 'blank', path: 'C:\\VMs')
    end
    assert_includes error.message, 'cloud or host_group'
    assert_empty @client.recorded_shells
  end

  def test_the_blank_host_under_a_named_scope_rides_the_template_rating
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(name: 'rated', cloud: 'lab-cloud', path: 'C:\\VMs',
                         vm_template: 'lab-golden-template')
    script = last_script

    assert_includes script, 'Get-SCCloud'
    assert_includes script, 'Get-SCVMTemplate', 'the template is resolved before the rating'
    assert_includes script, 'Get-SCVMHostRating -VMMServer $script:FogVmmServer -VMHost $fogCandidates',
                    'the measured rating set ranks the scoped candidates'
    assert_includes script, '-VMTemplate $fogTemplate', 'the rating rides the resolved template object'
    assert_includes script, 'Where-Object { $_.Rating -gt 0 }',
                    'zero-rated (unsuitable) hosts drop out — they never reach the ranking'
    assert_operator script.index('Where-Object { $_.Rating -gt 0 }'), :<,
                    script.index('Sort-Object Rating -Descending'), 'the filter rides ahead of the sort'
    assert_includes script, 'Sort-Object Rating -Descending', 'the top-rated host wins'
    assert_includes script, '$fogHost.Name', 'the create rides the resolved host'
    refute_includes script, "-VMHost 'node1", 'no literal host was named'
  end

  def test_a_blank_host_rating_with_a_hardware_profile_rides_the_profile
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(name: 'rated', cloud: 'lab-cloud',
                         hardware_profile: 'lab-profile')
    script = last_script

    assert_includes script, 'Get-SCHardwareProfile', 'the profile is resolved before the rating'
    assert_includes script, 'Get-SCVMHostRating -VMMServer $script:FogVmmServer -VMHost $fogCandidates',
                    'the measured rating set ranks the scoped candidates'
    assert_includes script, '-HardwareProfile $fogHwProfile', 'the rating rides the resolved profile object'
    assert_includes script, '$fogTarget = $fogHost.VMHost', 'the rated host carries its VMHost'
  end

  def test_a_blank_host_rating_with_no_source_takes_the_first_candidate
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(name: 'rated', cloud: 'lab-cloud')
    script = last_script

    assert_includes script, 'Get-SCCloud'
    assert_includes script, '$fogHost = $fogCandidates | Select-Object -First 1',
                    'Get-SCVMHostRating has no bare parameter set: the first scoped candidate answers'
    assert_includes script, '$fogTarget = $fogHost', 'the fallback host is a VMHost, not a rating row'
    refute_includes script, 'Get-SCVMHostRating', 'no unbindable rating call is composed'
  end

  def test_the_compound_create_composes_children_under_one_job_group_guid
    answer('{"vm": null, "job": null, "completed": false}')

    assert_max_winrm_calls(@client, **WinRmBudgetHelper::BUDGETS[:scvmm_new_vm]) do
      @client.new_scvmm_vm(
        name: 'mockvm2', vm_host: 'node1.example.com', path: 'C:\\VMs',
        vm_template: 'lab-golden-template',
        network_adapters: [{ vm_network: 'lab-vlan-network', vm_subnet: 'lab-subnet-0' }],
        hard_drives: [{ bus: 0, lun: 1, controller_type: 'SCSI', path: 'C:\\VMs',
                        file_name: 'mockvm2.vhdx', size: 64_424_509_440 }]
      )
    end

    script = last_script

    assert_includes script, '$fogJobGroup = [Guid]::NewGuid()'
    assert_equal 3, script.scan('-JobGroup $fogJobGroup').size, 'two children plus the VM create share ONE GUID'
    # The NIC child rides the JobGroup set WITHOUT -VMHost (measured: the
    # VMHost set mandates -LogicalSwitch and NREs on a missing one).
    assert_includes script, 'New-SCVirtualNetworkAdapter -VMMServer $script:FogVmmServer -JobGroup'
    refute_includes script, 'IPv4AddressPool',
                    'the JobGroup set has no pool parameter: the pool rides the post-create grant'
    assert_includes script, '$fogNicNetwork = Get-SCVMNetwork',
                    'the typed fabric ref resolves to a live object before composing'
    assert_includes script, '-VMNetwork $fogNicNetwork'
    assert_includes script, '-VMSubnet $fogNicSubnet -Synthetic',
                    'the NIC child rides the synthetic switch (Gen-2 refuses the default)'
    assert_includes script, 'New-SCVirtualDiskDrive'
    assert_includes script, '-VirtualHardDiskSizeMB 61440', 'the disk child rides the shared MB composition'
    assert_includes script, '$null = New-SCVirtualDiskDrive', 'every child is stdout-suppressed'
    refute_includes script, 'New-SCVirtualDVDDrive', 'the DVD child source is deleted'
    assert_includes script, 'Get-SCVMTemplate', 'the template is resolved name-or-GUID before composing'
    assert_includes script, '-VMTemplate $fogTemplate', 'the create rides the resolved template object'
    refute_includes script, "-VMTemplate 'lab-golden-template'", 'a raw template ref never reaches -VMTemplate'
    assert_includes script, '-RunAsynchronously'
    assert_includes script, "-JobVariable 'fogJob'"
    refute_includes script, 'Start-Sleep', 'the create answers immediately — no in-window wait'
    refute_includes script, '$fogJob.Status', 'an in-window job-status read kills the process'
    refute_includes script, 'Get-SCJob', 'the job wait belongs to the plugin handoff'
    assert_includes script, 'completed = $false'
    assert_includes script, "-Name 'mockvm2'", 'the final read falls back to the guarded name'
    assert_includes script, 'ResultObjectID', "the job's result object carries the new machine"
    assert_includes script, '$fogExisting', 'the duplicate-name guard precedes every mutation'
    refute_includes script, 'Add-Type'
  end

  def test_a_bare_create_composes_the_scsi_adapter_once_before_the_disk_children
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(
      name: 'scsi-bare', vm_host: 'node1.example.com', path: 'C:\\VMs',
      hard_drives: [
        { bus: 0, lun: 0, controller_type: 'SCSI', path: 'C:\\VMs', file_name: 'one.vhdx', size: 1_048_576 },
        { bus: 0, lun: 1, controller_type: 'SCSI', path: 'C:\\VMs', file_name: 'two.vhdx', size: 1_048_576 }
      ]
    )
    script = last_script
    adapter = '$null = New-SCVirtualScsiAdapter -VMMServer $script:FogVmmServer -JobGroup $fogJobGroup'

    assert_equal 1, script.scan(adapter).size
    assert_operator script.index(adapter), :<, script.index('New-SCVirtualDiskDrive')
  end

  def test_a_template_create_does_not_compose_a_scsi_adapter
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(
      name: 'scsi-template', vm_template: 'lab-golden-template', vm_host: 'node1.example.com', path: 'C:\\VMs',
      hard_drives: [{ bus: 0, lun: 0, controller_type: 'SCSI', path: 'C:\\VMs',
                      file_name: 'one.vhdx', size: 1_048_576 }]
    )

    refute_includes last_script, 'New-SCVirtualScsiAdapter'
  end

  def test_a_blank_ref_on_the_second_nic_emits_nothing_and_leaks_no_variable
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(
      name: 'two-nics', vm_host: 'node1.example.com', path: 'C:\\VMs',
      network_adapters: [
        { vm_subnet: 'lab-subnet-0' },
        { vm_network: 'lab-vlan-network', vm_subnet: '' }
      ]
    )
    script = last_script
    nic_calls = script.lines.select { |line| line.include?('New-SCVirtualNetworkAdapter') }

    assert_equal 2, nic_calls.size
    assert_includes nic_calls.first, '-VMSubnet $fogNicSubnet'
    refute_includes nic_calls.first, '-VMNetwork', 'the first NIC named no network'
    assert_includes nic_calls.last, '-VMNetwork $fogNicNetwork'
    refute_includes nic_calls.last, '-VMSubnet',
                    "a blank ref emits no parameter — NIC #1's resolved object must not leak: #{nic_calls.last}"
  end

  def test_a_childless_create_composes_no_children
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(name: 'blank', vm_host: 'node1.example.com', path: 'C:\\VMs')
    script = last_script

    refute_includes script, 'New-SCVirtualNetworkAdapter'
    refute_includes script, 'New-SCVirtualDiskDrive'
    refute_includes script, 'New-SCVirtualDVDDrive'
    refute_includes script, 'JobGroup', 'a childless create composes no GUID and claims none'
    assert_includes script, 'New-SCVirtualMachine'
  end

  def test_identical_fabric_refs_across_nics_resolve_once
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(
      name: 'dedup-nics', vm_host: 'node1.example.com', path: 'C:\\VMs',
      network_adapters: [{ vm_network: 'lab-vlan-network' }, { vm_network: 'lab-vlan-network' }]
    )
    script = last_script

    assert_equal 1, script.scan('Get-SCVMNetwork').size,
                 'the second NIC rides the first NIC resolved variable — one lookup per ref'
    assert_equal 2, script.scan('New-SCVirtualNetworkAdapter').size, 'both NIC children still compose'
  end

  def test_an_edit_with_no_changes_writes_nothing_and_answers_the_resolved_row
    answer('{"vm": {"Name": "x"}}')

    row = @client.set_scvmm_vm(id: VM_ID)
    script = last_script

    refute_includes script, 'Set-SCVirtualMachine', 'no changes: no write — the resolved row IS the answer'
    assert_equal 'x', row[:name]
  end

  def test_the_refresh_captures_the_read_object_with_a_scan_only_as_fallback
    answer('{"vm": {"Name": "x"}}')

    @client.refresh_scvmm_vm(id: VM_ID)
    script = last_script

    assert_includes script, '$fogRead = Read-SCVirtualMachine -VM $fogVM',
                    'the read answer IS the row — no second full scan on the normal path'
    assert_includes script, 'if ($null -eq $fogRead)', 'the scan rides only the null-fallback'
  end

  # --- D6: every NIC leaves the create with a KNOWN static MAC -----------------

  def test_an_explicit_mac_rides_static_and_reports_in_the_chosen_list
    answer('{"vm": null, "job": null, "completed": false, "chosen_macs": []}')

    @client.new_scvmm_vm(
      name: 'mac-explicit', vm_host: 'node1.example.com', path: 'C:\\VMs',
      network_adapters: [{ mac_address: '00-15-5D-01-02-03' }]
    )
    script = last_script

    assert_includes script, "-MACAddress '00:15:5d:01:02:03'", 'the address rides the canonical normalized form'
    assert_includes script, "-MACAddressType 'Static'"
    assert_includes script,
                    "$fogChosenMacs += [PSCustomObject]@{ index = 0; mac_address = '00:15:5d:01:02:03'; mac_address_pool_id = $null }",
                    'the caller MAC joins the chosen list with its NIC index'
    assert_includes script, "$fogTaken['00155d010203'] = $true", 'the explicit MAC seeds the taken set'
    refute_includes script, 'Get-SCMACAddressPool', 'an explicit MAC picks from no pool'
    refute_includes script, '$fogPickedMac', 'an explicit NIC walks no range'
  end

  def test_a_pool_picking_nic_composes_the_deterministic_picker
    answer('{"vm": null, "job": null, "completed": false, "chosen_macs": []}')

    @client.new_scvmm_vm(
      name: 'mac-pool', vm_host: 'node1.example.com', path: 'C:\\VMs',
      network_adapters: [{ mac_address_pool: 'lab-mac-pool' }],
      avoid_macs: ['00:15:5D:AA:BB:CC']
    )
    script = last_script

    assert_includes script, '$fogTaken = @{}', 'the taken set seeds once per script'
    assert_includes script, "$fogTaken['00155daabbcc'] = $true", 'the avoid list seeds bare lowercase hex'
    assert_includes script, 'Get-SCVirtualNetworkAdapter -VMMServer $script:FogVmmServer -All',
                    'every live adapter joins the taken set before any pick'
    assert_includes script, '$fogMacPool = Get-SCMACAddressPool', 'the pool resolves name-or-GUID'
    assert_includes script, 'Get-SCMACAddress -VMMServer $script:FogVmmServer -MACAddressPool $fogMacPool',
                    'the pool grants join the taken set'
    assert_includes script, '[Convert]::ToUInt64', 'the range rides uint64 arithmetic, never materialized'
    assert_includes script, '-MACAddress $fogPickedMac -MACAddressType \'Static\''
    assert_includes script, 'index = 0', 'the pick reports its NIC index'
    assert_includes script, 'the MAC address pool is exhausted', 'an exhausted pool refuses before the create'
    refute_includes script, 'Add-Type'
  end

  def test_two_pool_nics_share_one_taken_set_and_never_collide
    answer('{"vm": null, "job": null, "completed": false, "chosen_macs": []}')

    @client.new_scvmm_vm(
      name: 'mac-two', vm_host: 'node1.example.com', path: 'C:\\VMs',
      network_adapters: [{ mac_address_pool: 'lab-mac-pool' }, { mac_address_pool: 'lab-mac-pool' }]
    )
    script = last_script

    assert_equal 1, script.scan('$fogTaken = @{}').size, 'one taken set spans both picks'
    assert_equal 2, script.scan('$fogPickedMac = $null').size, 'each NIC walks the range itself'
    assert_equal 2, script.scan('$fogChosenMacs +=').size, 'both picks report'
  end

  def test_a_malformed_avoid_mac_is_refused_before_the_wire
    assert_raises(ArgumentError) do
      @client.new_scvmm_vm(name: 'mac-bad', vm_host: 'node1.example.com', path: 'C:\\VMs',
                           avoid_macs: ['00:15:5D:ZZ'])
    end

    assert_empty @client.recorded_shells, 'the refusal costs no wire'
  end

  def test_the_all_zeros_mac_is_refused_on_every_mac_surface
    assert_raises(ArgumentError) do
      @client.new_scvmm_vm(name: 'mac-zero', vm_host: 'node1.example.com', path: 'C:\\VMs',
                           network_adapters: [{ mac_address: '00:00:00:00:00:00' }])
    end
    assert_raises(ArgumentError) do
      @client.new_scvmm_vm(name: 'mac-zero', vm_host: 'node1.example.com', path: 'C:\\VMs',
                           avoid_macs: ['0-0-0-0-0-0'])
    end

    assert_empty @client.recorded_shells
  end

  def test_the_answer_maps_the_chosen_macs
    answer('{"vm": null, "job": null, "completed": false, ' \
           '"chosen_macs": [{"index": 0, "mac_address": "00:15:5d:01:02:03", "mac_address_pool_id": "abc"}]}')

    reply = @client.new_scvmm_vm(name: 'mac-answer', vm_host: 'node1.example.com', path: 'C:\\VMs',
                                 network_adapters: [{ mac_address_pool: 'lab-mac-pool' }])

    assert_equal [{ index: 0, mac_address: '00:15:5d:01:02:03', mac_address_pool_id: 'abc' }], reply[:chosen_macs]
  end

  def test_the_create_answer_captures_and_maps_precreate_adapter_ids
    answer('{"vm": null, "job": null, "completed": false, ' \
           '"existing_adapter_ids": ["template-adapter"]}')

    reply = @client.new_scvmm_vm(name: 'adapter-answer', vm_template: 'lab-golden-template',
                                 vm_host: 'node1.example.com', path: 'C:\\VMs')

    assert_equal ['template-adapter'], reply[:existing_adapter_ids]

    script = last_script

    assert_includes script, 'Get-SCVirtualNetworkAdapter -VMTemplate $fogTemplate'
    assert_operator script.index('Get-SCVirtualNetworkAdapter -VMTemplate $fogTemplate'), :<,
                    script.index('New-SCVirtualMachine '), 'the ids are captured before the create'
  end

  def test_a_hardware_profile_create_captures_precreate_adapter_ids
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(name: 'profile-answer', hardware_profile: 'lab-profile',
                         vm_host: 'node1.example.com', path: 'C:\\VMs')

    assert_includes last_script, 'Get-SCVirtualNetworkAdapter -HardwareProfile $fogHwProfile'
  end

  # --- create-time VLANs --------------------------------------------------------

  def test_a_vlan_id_rides_enabled_and_the_id_on_the_child
    answer('{"vm": null, "job": null, "completed": false, "chosen_macs": []}')

    @client.new_scvmm_vm(
      name: 'vlan-one', vm_host: 'node1.example.com', path: 'C:\\VMs',
      network_adapters: [{ vlan_id: 5 }, { vlan_id: 4094 }]
    )
    script = last_script
    nic_calls = script.lines.select { |line| line.include?('New-SCVirtualNetworkAdapter') }

    assert_includes nic_calls.first, '-VLanEnabled $true -VLanID 5'
    assert_includes nic_calls.last, '-VLanID 4094', 'the range upper boundary rides'
  end

  def test_an_out_of_range_vlan_id_is_refused_before_the_wire
    [0, 4095, 'abc'].each do |bad|
      assert_raises(ArgumentError) do
        @client.new_scvmm_vm(name: 'vlan-bad', vm_host: 'node1.example.com', path: 'C:\\VMs',
                             network_adapters: [{ vlan_id: bad }])
      end
    end

    assert_empty @client.recorded_shells
  end

  def test_a_duplicate_name_refuses_before_any_mutation
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(name: 'mockvm2', vm_host: 'node1.example.com', path: 'C:\\VMs',
                         network_adapters: [{ vm_network: 'n' }])
    script = last_script
    guard_at = script.index('$fogExisting')
    create_at = script.index('New-SCVirtualMachine ')
    child_at = script.index('New-SCVirtualNetworkAdapter')

    refute_nil guard_at
    assert_operator guard_at, :<, create_at, 'the duplicate guard precedes the create'
    assert_operator guard_at, :<, child_at, 'the duplicate guard precedes every child (zero mutations)'
    assert_includes script, Fog::Hyperv::Utils::Scvmm::REFUSED
  end

  def test_a_generation_on_a_clone_is_refused
    error = assert_raises(ArgumentError) do
      @client.new_scvmm_vm(name: 'clone', vm_template: 'lab-golden-template',
                           vm_host: 'node1.example.com', path: 'C:\\VMs', generation: 2)
    end
    assert_includes error.message, 'comes from its template'

    answer('{"vm": null, "job": null, "completed": false}')
    @client.new_scvmm_vm(name: 'blank', vm_host: 'node1.example.com', path: 'C:\\VMs', generation: 2)

    assert_includes last_script, '-Generation 2', 'the blank set carries it'
  end

  def test_the_create_answers_the_job_handoff_shape
    answer(<<~JSON)
      {"vm": {"VMId": "#{VM_ID}", "ID": "#{SCVMM_ID}", "Name": "mockvm2", "Status": "Running"},
      "job": {"Id": "c3f8091a", "Name": "Create mockvm2", "Status": "Completed"}, "completed": true}
    JSON

    reply = @client.new_scvmm_vm(name: 'mockvm2', vm_host: 'node1.example.com', path: 'C:\\VMs')

    assert_equal VM_ID, reply[:vm][:id]
    assert_equal 'Completed', reply[:job][:status]
    assert reply[:completed]
  end

  def test_the_create_answers_immediately_with_the_job_id_for_the_handoff
    answer(<<~JSON)
      {"vm": {"VMId": "#{VM_ID}"}, "job": {"Id": "c3f8091a"}, "completed": false}
    JSON

    reply = @client.new_scvmm_vm(name: 'slow', vm_host: 'node1.example.com', path: 'C:\\VMs')

    refute reply[:completed], 'the ScvmmJobWait handoff shape'
    assert_equal VM_ID, reply[:vm][:id]
    assert_equal 'c3f8091a', reply[:job][:id]
    refute_includes last_script, 'Start-Sleep', 'the measured wire kills any in-window wait'
    refute_includes last_script, 'Get-SCJob', 'the job read belongs to the handoff'
    refute_includes last_script, '(Get-Date)', 'no window is composed from the setting anymore'
  end

  def test_the_create_answer_falls_back_to_the_scvmm_id_while_the_machine_is_unplaced
    answer(<<~JSON)
      {"vm": {"VMId": null, "ID": "#{SCVMM_ID}"}, "job": {"Id": "c3f8091a"}, "completed": false}
    JSON

    reply = @client.new_scvmm_vm(name: 'slow', vm_host: 'node1.example.com', path: 'C:\\VMs')

    assert_equal SCVMM_ID, reply[:vm][:id], 'the immediate answer can read the machine before the VMId materializes'
    assert_equal SCVMM_ID, reply[:vm][:scvmm_id]
  end

  def test_a_name_carrying_quotes_and_punctuation_is_psquoted_verbatim
    answer('{"vm": null, "job": null, "completed": false}')
    name = "mock'vm; (1)"

    @client.new_scvmm_vm(name: name, vm_host: 'node1.example.com', path: 'C:\\VMs')

    assert_includes last_script, "-Name 'mock''vm; (1)'", 'the quote doubles, the rest rides verbatim'
  end

  # --- the edit / power / refresh verbs ----------------------------------------

  def test_the_edit_verbs_splat_only_the_named_changes
    answer("{\"vm\": {\"VMId\": \"#{VM_ID}\", \"Name\": \"mockvm1\", \"Memory\": 8192}}")

    row = @client.set_scvmm_vm(id: VM_ID, memory: 8192)
    script = last_script

    assert_equal 8192 * 1_048_576, row[:memory_startup]
    # The whole Set line: the named change rides, and no unnamed parameter
    # does — the preamble's own `-Name VirtualMachineManager` is not the
    # edit's, so the assertion is the line, not a bare substring. The write
    # captures the returned object; the mutating verbs carry no
    # -VMMServer; the line proves it.
    assert_includes script, '$fogSet = Set-SCVirtualMachine -VM $fogVM -MemoryMB 8192'
    refute_includes script, '-Description'
  end

  # --- the edit surface: TPM, the ordered owners, the off-settings --------------

  def test_the_edit_rides_tpm_true_and_false
    answer('{"vm": null}')
    @client.set_scvmm_vm(id: VM_ID, tpm_enabled: true)

    assert_includes last_script, '-TPMEnabled $true'
    assert_includes last_script, 'Get-Command Set-SCVirtualMachine'
    assert_includes last_script, 'Fog-ScvmmSentinel'
    assert_includes last_script, '$fogVM.Generation -ne 2'

    answer('{"vm": null}')
    @client.set_scvmm_vm(id: VM_ID, tpm_enabled: false)

    assert_includes last_script, '-TPMEnabled $false', 'the false form disables the TPM'
    assert_includes last_script, 'Get-Command Set-SCVirtualMachine', 'the false form still guards older servers'
    refute_includes last_script, '$fogVM.Generation -ne 2', 'only enabling needs the Gen-2 check'
  end

  def test_the_edit_resolves_the_preferred_owners_in_order
    answer('{"vm": null}')

    @client.set_scvmm_vm(id: VM_ID, highly_available: true,
                         preferred_owners: ['node-b.example.com', 'node-a.example.com'])
    script = last_script
    b_at = script.index("'node-b.example.com'")
    a_at = script.index("'node-a.example.com'")

    refute_nil b_at
    assert_operator b_at, :<, a_at, 'the failover priority is the caller array verbatim'
    assert_includes script, '-ClusterPreferredOwner $fogOwners'
    assert_includes script, '-HighlyAvailable $true'
  end

  def test_the_edit_refuses_the_off_settings_while_the_machine_is_not_off
    answer('{"vm": null}')

    @client.set_scvmm_vm(id: VM_ID, dynamic_memory_enabled: true)
    script = last_script

    assert_includes script, 'require the machine Off'
    assert_includes script, '$fogSet = Set-SCVirtualMachine -VM $fogVM -DynamicMemoryEnabled $true'
  end

  def test_the_blank_create_drops_the_disk_storage_classification
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(name: 'vm', vm_host: 'node1.example.com', path: 'C:\\VMs',
                         hard_drives: [{ bus: 0, lun: 0, controller_type: 'SCSI', path: 'C:\\VMs',
                                         file_name: 'vm.vhdx', size: 16_777_216_000,
                                         storage_classification: 'lab-csv' }])
    script = last_script

    refute_includes script, '-StorageClassification',
                    'a blank create reads the classification as a change and SCVMM rejects it'
    refute_includes script, '$fogStorageClass'
  end

  def test_the_template_create_drops_the_disk_storage_classification_for_new_disks
    answer('{"vm": null, "job": null, "completed": false}')

    @client.new_scvmm_vm(name: 'vm', vm_host: 'node1.example.com', path: 'C:\\VMs',
                         vm_template: 'lab-golden-template',
                         hard_drives: [{ bus: 0, lun: 0, controller_type: 'SCSI', path: 'C:\\VMs',
                                         file_name: 'vm.vhdx', size: 16_777_216_000,
                                         storage_classification: 'lab-csv' }])
    script = last_script

    refute_includes script, '-StorageClassification'
    refute_includes script, '$fogStorageClass'
  end

  def test_the_edit_drops_the_bounds_when_dynamic_memory_is_turned_off
    answer('{"vm": null}')

    @client.set_scvmm_vm(id: VM_ID, dynamic_memory_enabled: false, memory_minimum: 512, memory_maximum: 8192)
    script = last_script

    assert_includes script, '-DynamicMemoryEnabled $false'
    refute_includes script, '-DynamicMemoryMinimumMB'
    refute_includes script, '-DynamicMemoryMaximumMB'
  end

  def test_the_edit_keeps_the_bounds_when_dynamic_memory_is_unnamed
    answer('{"vm": null}')

    @client.set_scvmm_vm(id: VM_ID, memory_minimum: 512, memory_maximum: 8192)
    script = last_script

    assert_includes script, '-DynamicMemoryMinimumMB 512'
    assert_includes script, '-DynamicMemoryMaximumMB 8192'
  end

  def test_each_power_verb_costs_one_shell_and_answers_its_verdict
    answer('{"started": true}')

    assert_equal({ started: true }, @client.start_scvmm_vm(id: VM_ID))
    assert_includes last_script, 'Start-SCVirtualMachine -VM $fogVM'

    answer('{"stopped": true}')
    @client.stop_scvmm_vm(id: VM_ID, turn_off: true)

    assert_includes last_script, 'Stop-SCVirtualMachine -Force'

    answer('{"restarted": true}')
    @client.restart_scvmm_vm(id: VM_ID)

    assert_includes last_script, 'Reset-SCVirtualMachine -VM $fogVM'
  end

  def test_a_graceful_restart_stops_through_the_guest_and_starts_again
    answer('{"restarted": true}')
    @client.restart_scvmm_vm(id: VM_ID, graceful: true)

    assert_operator last_script.index('$null = Stop-SCVirtualMachine -VM $fogVM'), :<,
                    last_script.index('$null = Start-SCVirtualMachine -VM $fogVM')
    refute_includes last_script, 'Reset-SCVirtualMachine'
    refute_includes last_script, 'Stop-SCVirtualMachine -Force'
    assert_equal 1, @client.recorded_shells.size
  end

  def test_the_power_verbs_stay_at_one_shell_each
    answer('{"started": true}')

    assert_max_winrm_calls(@client, **WinRmBudgetHelper::BUDGETS[:scvmm_vm_verbs]) do
      @client.start_scvmm_vm(id: VM_ID)
    end
    assert_equal 1, @client.recorded_shells.size
  end

  def test_the_removal_guards_checkpoints_and_stops_a_running_machine_first
    answer('{"removed": true, "name": "mockvm1"}')

    @client.remove_scvmm_vm(id: VM_ID, delete_vhd: true)
    script = last_script

    assert_includes script, '@($fogVM.VMCheckpoints | Where-Object { $_ }).Count -gt 0',
                    'PS 5.1 counts @($null) as ONE element — the guard filters falsy members first'
    refute_includes script, '-and $true', 'the guard is a plain if — no dead clause rides the non-forced shape'
    assert_includes script, 'FOG_SCVMM_REFUSED'
    assert_includes script, 'Stop-SCVirtualMachine -VM $fogVM -DiscardSavedState',
                    'a Saved machine takes the discard-saved-state set (the flags are separate sets, measured)'
    assert_includes script, 'Stop-SCVirtualMachine -VM $fogVM -Force',
                    'a live machine takes the force set'
    assert_includes script, 'Remove-SCVirtualMachine -VM $fogVM'
    refute_includes script, '-SkipFileRemoval', 'delete_vhd rides the live cmdlet default file removal'

    answer('{"removed": true, "name": "mockvm1"}')
    @client.remove_scvmm_vm(id: VM_ID, delete_vhd: false)

    assert_includes last_script, '-SkipFileRemoval', 'false keeps the files on the live cmdlet'

    answer('{"removed": true, "name": "mockvm1"}')
    @client.remove_scvmm_vm(id: VM_ID, force: true)

    refute_includes last_script, 'VMCheckpoints',
                    'a forced removal composes no checkpoint guard at all — the dead -and clause is gone'
  end

  def test_the_refresh_reads_the_machine_and_answers_the_mapped_row
    answer("{\"vm\": {\"VMId\": \"#{VM_ID}\", \"ID\": \"#{SCVMM_ID}\", \"Name\": \"mockvm1\", \"Status\": \"Running\"}}")

    row = @client.refresh_scvmm_vm(id: VM_ID)

    assert_includes last_script, 'Read-SCVirtualMachine -VM $fogVM'
    assert_equal VM_ID, row[:id]
    assert_equal SCVMM_ID, row[:scvmm_id]
  end

  # --- the job read --------------------------------------------------------------

  def test_the_job_read_costs_one_shell_and_answers_the_row
    answer('{"job": {"Id": "c3f8091a-2b3c-44d5-e6f7-08192a3b4c54", "Name": "Create mockvm2", "Status": "Completed"}}')

    job = @client.get_scvmm_job(id: 'c3f8091a-2b3c-44d5-e6f7-08192a3b4c54')

    assert_includes last_script, 'Get-SCJob -Id'
    assert_includes last_script, '-ErrorAction SilentlyContinue'
    assert_equal 'Completed', job[:status]
  end

  # The failed-job details ride the ErrorInfo shape — the
  # fields the live failed-job sample actually carried; the always-EMPTY ones
  # never ride. A missing or throwing field answers null, never a crash.
  def test_the_job_read_surfaces_the_measured_error_details
    answer('{"job": {"Id": "c3f8091a-2b3c-44d5-e6f7-08192a3b4c54", "Name": "Create mockvm2", ' \
           '"Status": "Failed", "Progress": "45", "ErrorCode": "FailedToAcquireLock", ' \
           '"ErrorMessage": "the lock could not be acquired", "RecommendedAction": "retry the operation"}}')
    job = @client.get_scvmm_job(id: 'c3f8091a-2b3c-44d5-e6f7-08192a3b4c54')
    script = last_script

    assert_equal 'Failed', job[:status]
    assert_equal '45', job[:progress]
    assert_equal 'FailedToAcquireLock', job[:error_code]
    assert_equal 'the lock could not be acquired', job[:error_message]
    assert_equal 'retry the operation', job[:recommended_action]
    assert_includes script, '$fogJob.ErrorInfo.Code', 'the primary source is the measured ErrorInfo shape'
    assert_includes script, '$fogJob.ErrorInfo.Problem'
    assert_includes script, '$fogJob.ErrorInfo.RecommendedAction'
    assert_includes script, '$fogJob.ErrorCodeString', 'the fallbacks ride for a row without ErrorInfo'
    assert_includes script, '$fogJob.CSMMessageString'
    refute_includes script, 'ExceptionDetails', 'the empty-on-sample fields never ride'
    refute_includes script, 'DetailedErrorCode'
  end

  def test_the_job_error_details_cap_at_five_hundred_chars
    long = 'x' * 600
    answer(<<~JSON)
      {"job": {"Id": "c3f8091a-2b3c-44d5-e6f7-08192a3b4c54", "Status": "Failed", "ErrorMessage": "#{long}"}}
    JSON

    job = @client.get_scvmm_job(id: 'c3f8091a-2b3c-44d5-e6f7-08192a3b4c54')

    assert_equal 500, job[:error_message].length, 'the persisted row stays bounded'
  end

  # The shared power-status fan-out source: ONE read answers every machine's
  # state — 50 hosts never pay 50 scans.
  def test_the_states_read_answers_every_machine_in_one_shell
    answer('{"states": [{"id": "ba2418aa-be76-5232-b80c-9a7fa236b877", "scvmm_id": "af5434f4", ' \
           '"state": "PowerOff"}, {"id": null, "scvmm_id": "af5434f4", "state": "UnderCreation"}]}')

    rows = assert_max_winrm_calls(@client, **WinRmBudgetHelper::BUDGETS[:scvmm_vm_states]) do
      @client.get_scvmm_vm_states
    end

    assert_equal 2, rows.size
    assert_equal 'PowerOff', rows.first[:state]
    assert_nil rows.last[:id], 'the unplaced machine answers a null VMId, never an empty string'
    assert_includes last_script, 'Get-SCVirtualMachine -VMMServer'
  end

  # The batch adapter MAC read: every machine's NIC addresses in ONE shell,
  # each row naming the machine by both identity shapes.
  def test_the_adapter_mac_read_answers_every_machine_in_one_shell
    answer('{"network_adapters": [{"vm_id": "ba2418aa", "scvmm_id": "af5434f4", "MACAddress": "00-15-5D-B4-DC-01"}]}')

    rows = assert_max_winrm_calls(@client, **WinRmBudgetHelper::BUDGETS[:scvmm_vm_adapters]) do
      @client.get_scvmm_vm_network_adapters
    end

    assert_equal 1, rows.size
    assert_equal '00-15-5D-B4-DC-01', rows.first[:mac_address]
    assert_includes last_script, 'Get-SCVirtualMachine -VMMServer $script:FogVmmServer',
                    'reads every machine and its VirtualNetworkAdapters in one shell'
    assert_includes last_script, 'VirtualNetworkAdapters'
  end

  def test_a_job_miss_raises_not_found
    answer('{"fog_error": "FOG_SCVMM_NOT_FOUND", "message": "no job matches gone"}')

    assert_raises(Fog::Errors::NotFound) do
      @client.get_scvmm_job(id: 'c3f8091a-2b3c-44d5-e6f7-08192a3b4c54')
    end

    # The wire id is a GUID: a non-GUID never rides a shell.
    before = @client.recorded_shells.size
    assert_raises(Fog::Errors::NotFound) { @client.get_scvmm_job(id: 'gone') }
    assert_equal before, @client.recorded_shells.size, 'the refusal happens in Ruby, before the shell'
  end

  # --- the hardened-host sweep: zero Add-Type across every composed script ------

  def test_zero_add_type_across_every_phase_two_script
    answer('{"vms": []}')
    @client.get_scvmm_vm
    answer('{"vm": {"Name": "x"}}')
    @client.get_scvmm_vm_display_summary(id: VM_ID)
    answer('{"vm": null, "job": null, "completed": false}')
    @client.new_scvmm_vm(name: 'x', vm_host: 'h', path: 'p', network_adapters: [{}])
    answer('{"vm": {"Name": "x"}}')
    @client.set_scvmm_vm(id: VM_ID)
    answer('{"removed": true}')
    @client.remove_scvmm_vm(id: VM_ID)
    answer('{"started": true}')
    @client.start_scvmm_vm(id: VM_ID)
    answer('{"stopped": true}')
    @client.stop_scvmm_vm(id: VM_ID)
    answer('{"restarted": true}')
    @client.restart_scvmm_vm(id: VM_ID)
    answer('{"vm": {"Name": "x"}}')
    @client.refresh_scvmm_vm(id: VM_ID)
    answer('{"job": {"Id": "j"}}')
    @client.get_scvmm_job(id: 'c3f8091a-2b3c-44d5-e6f7-08192a3b4c54')

    @client.recorded_shells.each do |call|
      refute_includes script_of(call), 'Add-Type', 'the composition stays CLM/WDAC-safe'
    end
  end
end
