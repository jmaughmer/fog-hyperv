# frozen_string_literal: true

require 'test_helper'

require_relative '../../support/recording_client'

require 'fog/hyperv/compute/models/vhd'
require 'fog/hyperv/compute/models/vhds'
require 'fog/hyperv/compute/requests/get_vhd'

# A GUID lookup rides the collection's documented identity — but Get-VHD has
# no -DiskIdentifier parameter set (and no parameterless set either). The
# identifier was being splatted as a parameter: a binding error on Real, and
# on Mock a silent fall-through to the whole fixture whose .first answered a
# DIFFERENT disk than the one asked for. The lookup now rides -VMId with a
# client-side filter when a VM was named, refuses clearly when none was, and
# never splats the identifier.
class UnitVhdsGetTest < Minitest::Test
  VM_ID = '416e49fd-28dd-413c-9743-aa9e69e4807d'
  DISK_GUID = 'e07370bc-7885-4308-a1f7-e538897a834d'
  OTHER_GUID = '36ded7e9-cd56-4cf0-8482-a72f27af2396'
  DISK_PATH = 'C:\Hyper-V\VirtualHardDisks\mockvm1.vhdx'

  def setup
    @client = TestSupport::RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
    @client.answer = [
      { disk_identifier: DISK_GUID, path: DISK_PATH },
      { disk_identifier: OTHER_GUID, path: 'C:\Hyper-V\VirtualHardDisks\other.vhdx' }
    ]
  end

  def test_a_bound_collection_resolves_a_guid_lookup_through_the_vm_set
    vhds = Fog::Hyperv::Compute::Vhds.new(service: @client, vm_id: VM_ID)

    vhd = vhds.get(DISK_GUID)

    assert_equal DISK_PATH, vhd.path, 'the lookup resolved to the disk it named, not its fixture neighbour'
    options = @client.recorded_shells.first[2]

    assert_equal VM_ID, options[:vm_id], 'the lookup rides -VMId'
    refute options.key?(:disk_identifier), 'the identifier is never splatted to Get-VHD as a parameter'
    refute options.key?(:path), 'the nil path placeholder never reaches the wire either'
  end

  # Get-VHD -Path reads [1] as a wildcard, so the path is escaped.
  def test_a_path_with_brackets_is_read_literally
    @client.get_vhd(path: 'C:\VMs\data[1].vhdx')

    assert_equal 'C:\VMs\data`[1`].vhdx', @client.recorded_shells.first[2][:path]
  end

  def test_a_standalone_guid_lookup_refuses_clearly_rather_than_searching_bare
    vhds = Fog::Hyperv::Compute::Vhds.new(service: @client)

    error = assert_raises(ArgumentError) { vhds.get(DISK_GUID) }

    assert_includes error.message, 'vm_id'
    assert_empty @client.recorded_shells, 'the refusal happens before the wire'
  end

  def test_a_guid_lookup_that_matches_no_disk_answers_not_found
    vhds = Fog::Hyperv::Compute::Vhds.new(service: @client, vm_id: VM_ID)
    missing = '2c60b75f-6437-4b39-b156-a90538413c1b'

    assert_raises(Fog::Errors::NotFound) { vhds.get(missing) }
  end

  def test_the_path_form_still_works
    vhds = Fog::Hyperv::Compute::Vhds.new(service: @client)

    vhd = vhds.get(DISK_PATH)

    assert_equal DISK_PATH, vhd.path
    options = @client.recorded_shells.first[2]

    assert_equal DISK_PATH, options[:path]
  end

  # The Mock half of the contract: the identifier filter resolves to its own
  # disk — it never falls through to the whole fixture and answers .first.
  def test_the_mock_resolves_a_guid_lookup_to_its_own_disk
    Fog.mock!
    mock_client = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')

    vhd = mock_client.vhds.get(DISK_GUID)

    assert_equal DISK_PATH, vhd.path
  ensure
    Fog.unmock!
  end
end
