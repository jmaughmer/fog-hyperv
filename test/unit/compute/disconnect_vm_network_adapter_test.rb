# frozen_string_literal: true

require 'test_helper'

require_relative '../../support/recording_client'

require 'fog/hyperv/compute/requests/disconnect_vm_network_adapter'

# Disconnect is addressed by the adapter id and answers nothing — the caller
# drops the association after the call. The request must reach the transport
# with the composed adapter lookup, never die on an undefined local before any
# wire traffic: the model's save_switch dispatches it whenever a NIC loses its
# switch, so a NameError here is a 500 on the host-edit form.
class UnitDisconnectVmNetworkAdapterTest < Minitest::Test
  VM_ID = '1c51c4ee-df90-4cee-a9f7-218888711248'
  NIC_ID = 'E8D4D2A6-3E3F-4C5B-9A78-1F2E3D4C5B6A'

  def setup
    @client = TestSupport::RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
  end

  def call_disconnect(**options)
    @client.disconnect_vm_network_adapter(computer_name: 'NODE2', **options)
  end

  def commands
    @client.recorded_shells.first[1]
  end

  def test_the_disconnect_addresses_one_adapter_by_id
    call_disconnect(vm_id: VM_ID, id: NIC_ID)

    assert_equal ['$VM = Get-VM', { id: VM_ID }], commands[0]
    assert_equal ['$NIC = $VM | Get-VMNetworkAdapter', { _by_id: NIC_ID }], commands[1]
    assert_equal ['$NIC | Disconnect-VMNetworkAdapter', {}], commands[2],
                 'the composed disconnect is the last command — the request reaches the transport'
    assert @client.recorded_shells.first[2][:skip_json],
           'the silent disconnect asks for no JSON tail'
  end

  def test_the_management_os_disconnect_looks_the_adapter_up_without_a_vm
    call_disconnect(id: NIC_ID, management_os: true)

    assert_equal ['$NIC = Get-VMNetworkAdapter', { _by_id: NIC_ID, management_os: true }], commands[0]
    assert_equal ['$NIC | Disconnect-VMNetworkAdapter', {}], commands[1]
  end

  def test_the_disconnect_needs_one_of_a_vm_or_the_management_os
    assert_raises(ArgumentError) { call_disconnect(id: NIC_ID) }
  end
end
