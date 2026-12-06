# frozen_string_literal: true

require 'test_helper'

require_relative '../../support/recording_client'

require 'fog/hyperv/compute/requests/connect_vm_network_adapter'

# Connect resolves the target switch in one command: by id, the script binds
# $Switch = Get-VMSwitch and passes the VARIABLE to -VMSwitch; by name, it
# passes -SwitchName with no lookup. The splatting token (@Switch) is not a
# variable reference — it fails on every real host — so the composed command
# is pinned here byte for byte.
class UnitConnectVmNetworkAdapterTest < Minitest::Test
  VM_ID = '1c51c4ee-df90-4cee-a9f7-218888711248'
  NIC_ID = 'E8D4D2A6-3E3F-4C5B-9A78-1F2E3D4C5B6A'
  SWITCH_ID = 'B1C3D5E7-9F0A-4B2C-8D6E-5A4F3E2D1C0B'

  def setup
    @client = TestSupport::RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
  end

  def commands
    @client.recorded_shells.first[1]
  end

  def script
    commands.map(&:first).join("\n")
  end

  def test_the_switch_id_connect_passes_the_bound_variable_not_a_splat
    @client.connect_vm_network_adapter(computer_name: 'NODE2', vm_id: VM_ID, id: NIC_ID, switch_id: SWITCH_ID)

    assert_equal ['$VM = Get-VM', { id: VM_ID }], commands[0]
    assert_equal ['$NIC = $VM | Get-VMNetworkAdapter', { _by_id: NIC_ID }], commands[1]
    assert_equal ['$Switch = Get-VMSwitch', { id: SWITCH_ID }], commands[2]
    assert_equal ['$NIC | Connect-VMNetworkAdapter -VMSwitch $Switch', {}], commands[3],
                 'the switch rides as the variable the script binds, never as a splatting token'
    refute_includes script, '@Switch'
    assert @client.recorded_shells.first[2][:skip_json],
           'the connect asks for no JSON tail'
  end

  def test_the_switch_name_connect_passes_the_name_and_no_switch_lookup
    @client.connect_vm_network_adapter(computer_name: 'NODE2', vm_id: VM_ID, id: NIC_ID,
                                       switch_name: 'Corp Switch')

    assert_equal ['$NIC | Connect-VMNetworkAdapter', { switch_name: 'Corp Switch' }], commands[2]
    refute_includes script, 'Get-VMSwitch', 'the name path passes -SwitchName; there is no switch lookup'
  end

  def test_the_management_os_connect_has_no_vm_lookup
    @client.connect_vm_network_adapter(computer_name: 'NODE2', id: NIC_ID, management_os: true,
                                       switch_id: SWITCH_ID)

    assert_equal ['$NIC = Get-VMNetworkAdapter', { _by_id: NIC_ID, management_os: true }], commands[0]
    assert_equal ['$Switch = Get-VMSwitch', { id: SWITCH_ID }], commands[1]
    assert_equal ['$NIC | Connect-VMNetworkAdapter -VMSwitch $Switch', {}], commands[2]
  end

  def test_connect_needs_one_of_a_vm_or_the_management_os
    assert_raises(ArgumentError) do
      @client.connect_vm_network_adapter(computer_name: 'NODE2', id: NIC_ID, switch_id: SWITCH_ID)
    end
  end
end
