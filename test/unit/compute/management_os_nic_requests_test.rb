# frozen_string_literal: true

require 'test_helper'

require_relative '../../support/recording_client'

require 'fog/hyperv/compute/requests/add_vm_network_adapter'
require 'fog/hyperv/compute/requests/connect_vm_network_adapter'
require 'fog/hyperv/compute/requests/disconnect_vm_network_adapter'
require 'fog/hyperv/compute/requests/get_vm_network_adapter'
require 'fog/hyperv/compute/requests/get_vm_network_adapter_vlan'
require 'fog/hyperv/compute/requests/remove_vm_network_adapter'
require 'fog/hyperv/compute/requests/rename_vm_network_adapter'
require 'fog/hyperv/compute/requests/set_vm_network_adapter'
require 'fog/hyperv/compute/requests/set_vm_network_adapter_vlan'

# Every NIC/VLAN request routes VM-vs-management BEFORE it looks at the vm_id.
#
# A real management-OS adapter does NOT carry a nil vm_id — Hyper-V answers
# it with the all-zero GUID, truthy and present — so a request that branches
# on vm_id alone dials Get-VM -Id 00000000-... for the management adapter:
# an unfiltered or doomed read depending on the file. The management flag
# routes first, and the all-zero GUID is treated as the management marker
# even when the flag is absent or false.
class UnitManagementOsNicRequestsTest < Minitest::Test
  ALL_ZERO = Fog::Hyperv::MANAGEMENT_OS_VM_ID
  VM_ID = '1c51c4ee-df90-4cee-a9f7-218888711248'
  NIC_ID = 'E8D4D2A6-3E3F-4C5B-9A78-1F2E3D4C5B6A'

  # The nine requests, called with routing keys only.
  def requests
    {
      add: ->(keys) { @client.add_vm_network_adapter(computer_name: 'NODE2', **keys) },
      connect: ->(keys) { @client.connect_vm_network_adapter(computer_name: 'NODE2', id: NIC_ID, switch_name: 'SW', **keys) },
      disconnect: ->(keys) { @client.disconnect_vm_network_adapter(computer_name: 'NODE2', id: NIC_ID, **keys) },
      get: ->(keys) { @client.get_vm_network_adapter(computer_name: 'NODE2', id: NIC_ID, **keys) },
      get_vlan: ->(keys) { @client.get_vm_network_adapter_vlan(computer_name: 'NODE2', id: NIC_ID, **keys) },
      remove: ->(keys) { @client.remove_vm_network_adapter(computer_name: 'NODE2', id: NIC_ID, **keys) },
      rename: ->(keys) { @client.rename_vm_network_adapter(computer_name: 'NODE2', id: NIC_ID, new_name: 'n', **keys) },
      set: ->(keys) { @client.set_vm_network_adapter(computer_name: 'NODE2', id: NIC_ID, **keys) },
      set_vlan: ->(keys) { @client.set_vm_network_adapter_vlan(computer_name: 'NODE2', id: NIC_ID, **keys) }
    }
  end

  def call_with
    @client = TestSupport::RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
    yield @client
    entry = @client.recorded_shells.first
    # run_cmdlist records the cmdlist; a bare run_cmd records one line —
    # normalized here so every request answers the same shape.
    entry[0] == :run_cmd ? [[entry[1], entry[2]]] : entry[1]
  end

  def dials_get_vm?(commands)
    commands.any? { |cmd, _opts| cmd == '$VM = Get-VM' }
  end

  def management_adapter_carries_the_flag?(commands)
    cmd, opts = commands.first
    cmd.to_s.include?('NetworkAdapter') && opts.is_a?(Hash) && opts[:management_os] == true
  end

  # Every management shape — the flag with a nil vm_id, the flag with the
  # all-zero vm_id both keys present (the caller's real shape), and the
  # all-zero vm_id with the flag absent or false — routes to the management
  # branch and never dials Get-VM.
  def test_a_management_adapter_never_rides_the_vm_branch
    [
      { management_os: true, vm_id: nil },
      { management_os: true, vm_id: ALL_ZERO },
      { vm_id: ALL_ZERO },
      { management_os: false, vm_id: ALL_ZERO }
    ].each do |keys|
      requests.each do |name, call|
        commands = call_with do |client|
          @client = client
          call.call(keys)
        end

        refute dials_get_vm?(commands),
               "#{name} dialed Get-VM for a management adapter (#{keys.inspect})"
        assert management_adapter_carries_the_flag?(commands),
               "#{name} did not carry the management marker (#{keys.inspect}): #{commands.first.inspect}"
      end
    end
  end

  # A real VM's identifier still rides the VM branch — the widening stops
  # exactly at the management marker.
  def test_a_vm_adapter_still_rides_the_vm_branch
    requests.each do |name, call|
      commands = call_with do |client|
        @client = client
        call.call(vm_id: VM_ID)
      end

      assert_equal ['$VM = Get-VM', { id: VM_ID }], commands[0],
                   "#{name} must dial its own VM (got #{commands.first.inspect})"
      refute management_adapter_carries_the_flag?(commands),
             "#{name} carried a management marker for a VM adapter"
    end
  end

  # F24's outlier: the VLAN read used to branch on KEY PRESENCE, so the
  # management caller (which always passes both keys) took the VM branch
  # with a nil vm_id — an unfiltered Get-VM over the wire. Both keys
  # present with a nil vm_id must now resolve via -ManagementOS.
  def test_the_vlan_read_resolves_a_nil_vm_id_management_adapter_via_management_os
    commands = call_with do |client|
      @client = client
      @client.get_vm_network_adapter_vlan(computer_name: 'NODE2', id: NIC_ID, management_os: true, vm_id: nil)
    end

    refute dials_get_vm?(commands), 'the key-presence branch is gone: a nil vm_id never dials Get-VM'
    assert_equal ['$NIC = Get-VMNetworkAdapter', { management_os: true, _by_id: NIC_ID }], commands[0]
  end
end
