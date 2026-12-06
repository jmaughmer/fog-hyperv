# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/compute/models/server'
require 'fog/hyperv/compute/models/servers'
require 'fog/hyperv/compute/requests/get_vm'
require_relative '../../support/recording_client'

# The id-vs-name discrimination Servers#get performs for every identifier.
# The shape is version-free: Hyper-V mints v4 GUIDs, but an imported or
# legacy machine can arrive with another version, and a version-strict
# constant silently routed those identifiers to a name filter that answers
# NotFound for an identifier that does exist. A dashless string is no GUID
# at all and still rides the name path.
class UnitServersGetTest < Minitest::Test
  V4_GUID = '6cc7ff7b-2d34-4b52-8f97-5f0fef77e04e'
  # A version-one shape (the version nibble is 1, not 4).
  V1_GUID = '2c60b75f-6437-1b39-b156-a90538413c1b'

  def setup
    @client = TestSupport::RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
    @client.answer = []
  end

  def test_a_non_v4_guid_rides_the_id_path
    @client.answer = [{ id: V1_GUID, name: 'legacy-vm' }]

    server = servers.get(V1_GUID)

    options = recorded_get_vm_options

    assert_equal V1_GUID, options[:id]
    assert_nil options[:name]
    assert_equal 'legacy-vm', server.name
  end

  def test_a_v4_guid_still_rides_the_id_path
    @client.answer = [{ id: V4_GUID, name: 'web1' }]

    servers.get(V4_GUID)

    options = recorded_get_vm_options

    assert_equal V4_GUID, options[:id]
    assert_nil options[:name]
  end

  def test_a_name_rides_the_name_path
    @client.answer = [{ id: V4_GUID, name: 'web1' }]

    servers.get('web1')

    options = recorded_get_vm_options

    assert_nil options[:id]
    assert_equal 'web1', options[:name]
  end

  def test_a_bare_hex_string_is_a_name_not_a_guid
    hex = '00000000000000000000000000000000'
    @client.answer = [{ id: V4_GUID, name: hex }]

    servers.get(hex)

    assert_nil recorded_get_vm_options[:id], 'a dashless string is a name, never an id'
  end

  # The constant contract itself: version-free, deliberately UNANCHORED
  # (consumers interpolate it mid-regex — WMI device paths), with the
  # anchored whole-string form beside it.
  def test_the_guid_constant_is_version_free_and_unanchored
    assert_match Fog::Hyperv::GUID_SHAPE, V1_GUID
    assert_match Fog::Hyperv::GUID_SHAPE, V4_GUID
    assert_match Fog::Hyperv::GUID, "microsoft:#{V4_GUID}",
                 'GUID must match inside a larger pattern — it is interpolated mid-regex'
    refute_match Fog::Hyperv::GUID_SHAPE, "#{V4_GUID}-extra",
                 'GUID_SHAPE is the whole-string form only'
  end

  def servers
    Fog::Hyperv::Compute::Servers.new(service: @client)
  end

  def recorded_get_vm_options
    entry = @client.recorded_shells.find { |kind, _cmd, _options| kind == :run_cmd }
    entry.last
  end
end
