# frozen_string_literal: true

require 'test_helper'
require 'fog/hyperv/compute/requests/add_scvmm_vm_network_adapter'
require 'fog/hyperv/compute/requests/set_scvmm_vm_network_adapter'
require 'fog/hyperv/compute/requests/remove_scvmm_vm_network_adapter'
require_relative '../../support/recording_client'
require_relative '../../support/winrm_budget_helper'

# The SCVMM NIC requests' contract: the adapter CRUD rides the probe's VM set,
# and every op stays at its one-shell budget.
class UnitScvmmNicPoolTest < Minitest::Test
  include WinRmBudgetHelper

  VM_ID = '416e49fd-28dd-413c-9743-aa3e69e4807d'
  NIC_ID = '90c5d6e7-f809-41a2-b3c4-d5e6f7081921'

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

  def last_script
    @client.recorded_shells.last[1]
  end

  def adapter_json(mac: '00-15-5D-B4-DC-01', type: 'Static')
    "{\"network_adapter\": {\"Id\": \"#{NIC_ID}\", \"VMId\": \"#{VM_ID}\", \"MACAddress\": \"#{mac}\", \"MACAddressType\": \"#{type}\"}}"
  end

  # --- the adapter CRUD ---------------------------------------------------------

  def test_the_add_costs_one_shell_and_carries_only_the_named_fabric_parameters
    answer(adapter_json)

    row = assert_max_winrm_calls(@client, **WinRmBudgetHelper::BUDGETS[:scvmm_nic_requests]) do
      @client.add_scvmm_vm_network_adapter(
        id: VM_ID, vm_network: 'mock-vlan-network', vm_subnet: 'mock-subnet-0',
        port_classification: 'mock-port-classification', vlans_enabled: true, vlan_id: 100
      )
    end

    assert_equal NIC_ID, row[:id]
    script = last_script

    assert_includes script, 'New-SCVirtualNetworkAdapter -VM $fogVM'
    refute_includes script, '-VM $fogVM -VMMServer',
                    'the add rides the VM set — no -VMMServer (measured: no set binds it with -VM)'
    # The typed-parameter family: each fabric ref resolves id-or-name to a
    # live object ahead of the verb, and the parameter rides the variable.
    assert_includes script, '$fogNicNetwork = Get-SCVMNetwork -VMMServer $script:FogVmmServer'
    assert_includes script, '-VMNetwork $fogNicNetwork'
    assert_includes script, '$fogNicSubnet = Get-SCVMSubnet'
    assert_includes script, '-VMSubnet $fogNicSubnet'
    assert_includes script, "Fog-ScvmmSentinel 'FOG_SCVMM_NOT_FOUND' 'no VM network matches mock-vlan-network'",
                    'the miss sentinel is ONE single-quoted literal — a hostile ref never rides a subexpression'
    assert_includes script, '-VLanEnabled $true'
    assert_includes script, '-VLanID 100 -Synthetic',
                    'the add verb rides the synthetic switch (Gen-2 refuses the default)'
    refute_includes script, '-LogicalNetwork'
    refute_includes script, 'Add-Type'
  end

  def test_the_add_verb_never_carries_a_logical_switch
    answer(adapter_json)

    @client.add_scvmm_vm_network_adapter(id: VM_ID, vm_network: 'mock-vlan-network')
    script = last_script

    refute_includes script, '-LogicalSwitch',
                    'no parameter set binds a machine with a logical switch'
    refute_includes script, 'Get-SCLogicalSwitch'
    refute_includes script, '-LogicalNetwork'
  end

  def test_the_add_signature_no_longer_accepts_a_logical_switch
    assert_raises(ArgumentError) do
      @client.add_scvmm_vm_network_adapter(id: VM_ID, logical_switch: 'lab-switch')
    end
  end

  def test_the_explicit_static_mac_path_rides_the_add
    answer(adapter_json(mac: '00-16-D3-CC-00-1A'))

    @client.add_scvmm_vm_network_adapter(id: VM_ID, mac_address: '00-16-D3-CC-00-1A', mac_address_type: 'Static')
    script = last_script

    assert_includes script, "-MACAddress '00:16:d3:cc:00:1a'"
    assert_includes script, "-MACAddressType 'Static'"
  end

  def test_a_plain_mac_address_is_written_static_in_colon_form
    answer(adapter_json)

    @client.set_scvmm_vm_network_adapter(id: VM_ID, network_adapter_id: NIC_ID, mac_address: '0016D3CC001A')

    assert_includes last_script, "-MACAddress '00:16:d3:cc:00:1a' -MACAddressType 'Static'"
  end

  def test_a_malformed_mac_address_is_refused_without_a_call
    assert_raises(ArgumentError) do
      @client.set_scvmm_vm_network_adapter(id: VM_ID, network_adapter_id: NIC_ID, mac_address: 'xyz')
    end
    assert_raises(ArgumentError) { @client.add_scvmm_vm_network_adapter(id: VM_ID, mac_address: 'xyz') }
    assert_empty @client.recorded_shells
  end

  def test_the_set_resolves_the_adapter_then_re_reads_the_answered_row
    answer(adapter_json(mac: '00-16-D3-CC-00-1A', type: 'Static'))

    row = @client.set_scvmm_vm_network_adapter(id: VM_ID, network_adapter_id: NIC_ID,
                                               mac_address: '00-16-D3-CC-00-1A', mac_address_type: 'Static')
    script = last_script

    assert_equal '00-16-D3-CC-00-1A', row[:mac_address]
    assert_includes script, 'Get-SCVirtualNetworkAdapter -VM $fogVM'
    assert_includes script, '$fogNic | Set-SCVirtualNetworkAdapter'
    assert_includes script, 'Select-Object'
    refute_includes script, '-Synthetic', 'the set edits an existing adapter; it never re-types it'
  end

  def test_the_set_never_emits_a_logical_switch_parameter
    answer(adapter_json(mac: '00-16-D3-CC-00-1A', type: 'Static'))

    @client.set_scvmm_vm_network_adapter(id: VM_ID, network_adapter_id: NIC_ID,
                                         vm_network: 'mock-vlan-network')
    script = last_script

    refute_includes script, '-LogicalSwitch',
                    'Set-SCVirtualNetworkAdapter carries no logical-switch parameter'
    refute_includes script, 'Get-SCLogicalSwitch', 'an unbindable ref resolves nothing on the edit path'
  end

  def test_the_remove_costs_one_shell_and_answers_the_verdict
    answer('{"removed": true}')

    verdict = @client.remove_scvmm_vm_network_adapter(id: VM_ID, network_adapter_id: NIC_ID)

    assert verdict[:removed]
    assert_includes last_script, '$fogNic | Remove-SCVirtualNetworkAdapter'
  end

  def test_an_adapter_miss_raises_not_found_before_any_write
    answer('{"fog_error": "FOG_SCVMM_NOT_FOUND", "message": "no virtual network adapter matches gone"}')

    error = assert_raises(Fog::Errors::NotFound) do
      @client.remove_scvmm_vm_network_adapter(id: VM_ID, network_adapter_id: 'gone')
    end

    assert_includes error.message, 'gone'
    assert_includes last_script, 'Get-SCVirtualNetworkAdapter -VM $fogVM',
                    'the miss rides the resolve inside the one shell; the verb never ran'
  end

  def test_the_set_adapter_with_no_parts_writes_nothing
    answer(adapter_json)

    @client.set_scvmm_vm_network_adapter(id: VM_ID, network_adapter_id: NIC_ID)
    script = last_script

    refute_includes script, 'Set-SCVirtualNetworkAdapter',
                    'no parts: no write — the resolved adapter IS the answer'
    refute_includes script, 'Get-SCVMNetwork', 'no refs: no fabric lookups compose'
  end

  def test_the_individual_failure_rides_the_shared_step_ledger
    answer('{"steps": [{"name": "set_adapter", "target": "adapter x", "result": "failed", "message": "locked"}], "completed": false}')

    error = assert_raises(Fog::Hyperv::Errors::ServiceError) do
      @client.set_scvmm_vm_network_adapter(id: VM_ID, network_adapter_id: NIC_ID, vlan_id: 7)
    end

    assert_equal 'locked', error.message
    assert_includes last_script, "Fog-Step 'set_adapter'"
  end

  def test_the_individual_set_keeps_the_zero_vlan
    answer(adapter_json)

    @client.set_scvmm_vm_network_adapter(id: VM_ID, network_adapter_id: NIC_ID, vlans_enabled: false, vlan_id: 0)

    assert_includes last_script, '-VLanEnabled $false -VLanID 0'
  end
end
