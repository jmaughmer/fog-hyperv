# frozen_string_literal: true

require 'test_helper'
require 'fog/hyperv/compute/requests/add_scvmm_vm_network_adapter'
require 'fog/hyperv/compute/requests/set_scvmm_vm_network_adapter'
require 'fog/hyperv/compute/requests/remove_scvmm_vm_network_adapter'
require 'fog/hyperv/compute/requests/grant_scvmm_mac_address'
require 'fog/hyperv/compute/requests/grant_scvmm_ip_address'
require 'fog/hyperv/compute/requests/revoke_scvmm_ip_address'
require_relative '../../support/recording_client'
require_relative '../../support/winrm_budget_helper'

# The SCVMM NIC + pool requests' contract: the adapter CRUD rides the
# probe's VM set, the MAC grant is the POST-create coupling (Grant-SCMACAddress
# targets an ALREADY-CREATED adapter), the IP grant is Foreman-IP-first (D7 —
# a named address rides -IPAddress, an absent one lets the pool
# auto-allocate), and every op stays at its one-shell budget.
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

    assert_includes script, "-MACAddress '00-16-D3-CC-00-1A'"
    assert_includes script, "-MACAddressType 'Static'"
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

  # --- the pool grants ----------------------------------------------------------

  def test_the_mac_grant_is_the_post_create_coupling
    answer(adapter_json(mac: '00-15-5D-B4-DC-01'))

    row = assert_max_winrm_calls(@client, **WinRmBudgetHelper::BUDGETS[:scvmm_pool_grants]) do
      @client.grant_scvmm_mac_address(id: VM_ID, network_adapter_id: NIC_ID, mac_address_pool: 'lab-mac-pool')
    end

    script = last_script

    assert_equal '00-15-5D-B4-DC-01', row[:mac_address]
    assert_includes script, 'Get-SCMACAddressPool'
    assert_includes script, 'Grant-SCMACAddress -MACAddressPool $fogPool -VirtualNetworkAdapter $fogNic'
    assert_includes script, "$_.Name -eq 'lab-mac-pool' -or $_.Id -eq 'lab-mac-pool'"
  end

  def test_the_mac_grant_carries_an_explicit_address_when_named
    answer(adapter_json(mac: '00:15:5d:b4:dc:01'))

    @client.grant_scvmm_mac_address(id: VM_ID, network_adapter_id: NIC_ID, mac_address_pool: 'lab-mac-pool',
                                    mac_address: '00-15-5D-B4-DC-01')

    assert_includes last_script,
                    'Grant-SCMACAddress -MACAddressPool $fogPool -VirtualNetworkAdapter $fogNic ' \
                    "-MACAddress '00:15:5d:b4:dc:01'",
                    'the named grant rides the canonical normalized address'
  end

  def test_a_malformed_explicit_grant_mac_is_refused_before_the_wire
    assert_raises(ArgumentError) do
      @client.grant_scvmm_mac_address(id: VM_ID, network_adapter_id: NIC_ID, mac_address_pool: 'lab-mac-pool',
                                      mac_address: '00:15:5D::XX')
    end

    assert_empty @client.recorded_shells, 'the refusal costs no wire'
  end

  def test_the_set_adapter_with_no_parts_writes_nothing
    answer(adapter_json)

    @client.set_scvmm_vm_network_adapter(id: VM_ID, network_adapter_id: NIC_ID)
    script = last_script

    refute_includes script, 'Set-SCVirtualNetworkAdapter',
                    'no parts: no write — the resolved adapter IS the answer'
    refute_includes script, 'Get-SCVMNetwork', 'no refs: no fabric lookups compose'
  end

  def test_the_ip_grant_is_foreman_ip_first
    answer('{"ip_address": "192.0.2.55"}')

    granted = @client.grant_scvmm_ip_address(id: VM_ID, network_adapter_id: NIC_ID,
                                             ip_address_pool: 'lab-ip-pool', ip_address: '192.0.2.55')
    script = last_script

    assert_equal '192.0.2.55', granted, 'the request answers the granted address itself'
    assert_includes script, 'Get-SCStaticIPAddressPool'
    assert_includes script,
                    'Grant-SCIPAddress -VMMServer $script:FogVmmServer -StaticIPAddressPool $fogPool',
                    'the measured grant surface: the pool rides its typed parameter'
    assert_includes script, '-GrantToObjectType VirtualNetworkAdapter -GrantToObjectID $fogNic.Id',
                    'the adapter is named by the generic grant surface (no adapter parameter exists)'
    assert_includes script, "-IPAddress '192.0.2.55'", 'Foreman named the address: it rides the grant'

    answer('{"ip_address": "192.0.2.56"}')
    granted = @client.grant_scvmm_ip_address(id: VM_ID, network_adapter_id: NIC_ID, ip_address_pool: 'lab-ip-pool')

    assert_equal '192.0.2.56', granted
    refute_includes last_script, "-IPAddress '", 'no named address: the pool auto-allocates'
  end

  def test_the_pool_miss_raises_not_found
    answer('{"fog_error": "FOG_SCVMM_NOT_FOUND", "message": "no MAC address pool matches gone"}')

    assert_raises(Fog::Errors::NotFound) do
      @client.grant_scvmm_mac_address(id: VM_ID, network_adapter_id: NIC_ID, mac_address_pool: 'gone')
    end
  end

  def test_the_revoke_costs_one_shell_and_answers_the_verdict
    answer('{"revoked": true}')

    verdict = @client.revoke_scvmm_ip_address(id: VM_ID, network_adapter_id: NIC_ID, ip_address: '192.0.2.55')

    assert verdict[:revoked]
    script = last_script

    assert_includes script, 'Get-SCIPAddress -VMMServer $script:FogVmmServer -GrantToObjectID $fogNic.Id -Assigned |'
    assert_includes script, "-contains '192.0.2.55'"
    refute_includes script, '-IPAddress ', 'the lookup by address and the lookup by adapter are separate parameter sets'
    assert_includes script,
                    'Revoke-SCIPAddress -VMMServer $script:FogVmmServer -AllocatedIPAddress $fogAlloc -ReturnToPool $true -Force'
  end

  def test_a_revoke_miss_answers_the_sentinel
    answer('{"fog_error": "FOG_SCVMM_NOT_FOUND", "message": "no allocated address matches gone"}')

    assert_raises(Fog::Errors::NotFound) do
      @client.revoke_scvmm_ip_address(id: VM_ID, network_adapter_id: NIC_ID, ip_address: '192.0.2.55')
    end
  end
end
