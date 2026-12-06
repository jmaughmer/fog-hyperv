# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/compute/models/network_adapter'
require_relative '../../support/recording_nic_service'

# The dirty-intent contract of the legacy->synthetic convert: the compound
# answers the NEW adapter, and every write the caller queued alongside
# is_legacy must land against that new identity — guard settings through the
# set, a dirty VLAN through the association, a caller-chosen switch_id through
# save_switch — while the answered row re-anchors everything else.
class UnitNetworkAdapterIntentTest < Minitest::Test
  def loaded_legacy(service, **over)
    Fog::Hyperv::Compute::NetworkAdapter.new(service: service,
                                             id: 'OLD-1',
                                             vm_id: 'VM-1',
                                             computer_name: 'HOST01.example.com',
                                             is_management_os: false,
                                             name: 'Legacy Network Adapter',
                                             is_legacy: true,
                                             connected: false,
                                             dynamic_mac_address_enabled: true,
                                             mac_address: Fog::Hyperv::Compute::NetworkAdapter::NIC_FALLBACK_MAC,
                                             ip_addresses: [], **over)
  end

  def verbs(service)
    service.calls.map(&:first)
  end

  def args_for(service, verb)
    service.calls.assoc(verb)&.last
  end

  def test_guard_writes_carry_across_the_convert_against_the_new_id
    service = TestSupport::RecordingNicService.new
    nic = loaded_legacy(service)
    nic.mac_address_spoofing = :On
    nic.dhcp_guard = :On
    nic.is_legacy = false
    nic.update

    assert_equal :convert, verbs(service).first, 'the shape change runs the compound first'
    assert_equal 'OLD-1', args_for(service, :convert)[:id], 'the compound is addressed by the OLD identity'
    set = args_for(service, :set)

    refute_nil set, 'guard settings the caller queued must still be written after the convert'
    assert_equal 'NEW-1', set[:id], 'the dead legacy id is gone; the set follows the answered adapter'
    assert_equal :On, set[:mac_address_spoofing]
    assert_equal :On, set[:dhcp_guard]
  end

  def test_a_dirty_vlan_is_saved_against_the_new_adapter_id
    service = TestSupport::RecordingNicService.new
    service.convert_row[:vlan_setting] = nil
    nic = loaded_legacy(service)
    nic.vlan_setting.operation_mode = :Access
    nic.vlan_setting.access_vlan_id = 200
    nic.is_legacy = false
    nic.update

    assert_equal 'NEW-1', args_for(service, :set_vlan)[:id],
                 'the caller VLAN describes the new adapter and saves against its id'
    assert_equal 200, args_for(service, :set_vlan)[:access_vlan_id]
  end

  def test_a_clean_vlan_association_is_dropped_after_the_convert
    service = TestSupport::RecordingNicService.new
    service.convert_row[:vlan_setting] = nil
    nic = loaded_legacy(service)
    nic.vlan_setting
    nic.is_legacy = false
    nic.update

    refute_includes verbs(service), :set_vlan,
                    'a VLAN nobody changed described the removed adapter: re-read, never rewritten'
    assert_nil nic.associations[:vlan_setting], 'the stale association is gone from the model'
  end

  def test_an_unchanged_switch_id_from_the_row_survives_the_convert
    service = TestSupport::RecordingNicService.new
    service.convert_row[:switch_id] = 'GUID-B'
    nic = loaded_legacy(service)
    nic.is_legacy = false
    nic.update

    assert_equal 'GUID-B', nic.switch_id, 'the row answers the switch and the caller said nothing: settle on it'
    refute_includes verbs(service), :connect, 'nothing changed: no reconnect behind the caller'
  end

  def test_a_caller_changed_switch_id_is_connected_after_the_convert
    service = TestSupport::RecordingNicService.new
    service.convert_row[:switch_id] = 'GUID-B'
    nic = loaded_legacy(service)
    nic.switch_id = 'GUID-C'
    nic.is_legacy = false
    nic.update

    connect = args_for(service, :connect)

    refute_nil connect, 'the script cannot carry a GUID; save_switch must still connect it'
    assert_equal 'NEW-1', connect[:id]
    assert_equal 'GUID-C', connect[:switch_id], 'the caller GUID beats the row the convert answered'
  end

  def loaded_on_switch(service, **over)
    Fog::Hyperv::Compute::NetworkAdapter.new(service: service,
                                             id: 'NIC-1',
                                             vm_id: 'VM-1',
                                             computer_name: 'HOST01.example.com',
                                             is_management_os: false,
                                             name: 'Network Adapter',
                                             is_legacy: false,
                                             switch_name: 'OldSwitch',
                                             switch_id: 'GUID-B',
                                             **over)
  end

  def test_a_caller_changed_switch_name_connects_by_name_and_drops_the_stale_id
    service = TestSupport::RecordingNicService.new
    nic = loaded_on_switch(service)
    nic.switch_name = 'NewSwitch'
    nic.update

    connect = args_for(service, :connect)

    refute_nil connect, 'a switch_name edit must still connect'
    assert_equal 'NewSwitch', connect[:switch_name]
    refute connect.key?(:switch_id),
           'the stored id still names the OLD switch; only the changed name identifies the new one'
    assert_nil nic.switch_id, 'the stale id is cleared once the name connect lands'
  end

  def test_clearing_both_switch_selectors_disconnects_the_adapter
    service = TestSupport::RecordingNicService.new
    nic = loaded_on_switch(service)
    nic.switch_name = nil
    nic.switch_id = nil
    nic.update

    disconnect = args_for(service, :disconnect)

    refute_nil disconnect, 'an adapter cleared of both selectors is disconnected, not reconnected'
    assert_equal 'NIC-1', disconnect[:id]
    assert_equal 'VM-1', disconnect[:vm_id]
  end
  # rubocop:enable Minitest/MultipleAssertions
end
