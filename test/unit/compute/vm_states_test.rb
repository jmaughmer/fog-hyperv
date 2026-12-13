# frozen_string_literal: true

require 'test_helper'

require 'fog/json'
require_relative '../../support/recording_client'

# The direct power-status fan-out: every machine's id/state in ONE
# projected read, so a 50-host estate never pays 50 scans. The state rides
# the wire integer mapped through the SAME enum the Server model casts —
# one source (VM_STATE_ENUM_VALUES), and a value the map cannot name answers
# nil rather than crashing the batch.
class UnitVmStatesTest < Minitest::Test
  GUID_A = '416e49fd-28dd-413c-9743-aa3e69e4807d'
  GUID_B = '20ff7fe3-fd54-425c-aa97-fbf3c2e7a868'

  def setup
    Fog.mock!
    Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')
  end

  def teardown
    Fog.unmock!
  end

  def build_client
    TestSupport::RecordingClient.new(
      hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test'
    )
  end

  def answer_with(client, body)
    client.exec_answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(body, '', 0)
  end

  # -- the script is one projected read -----------------------------------------

  def test_the_script_projects_every_machines_id_and_state_in_one_read
    client = build_client
    answer_with(client, '[]')

    client.get_vm_states
    _kind, script, options = client.recorded_shells.last

    assert_includes script, 'Get-VM | Select-Object Id, State',
                    'the fan-out is ONE projected read, never a per-machine scan'
    refute_match(/foreach|ForEach/, script, 'no per-machine loop rides the script')
    assert_empty options.reject { |key, _| key.to_s.start_with?('_') },
                 'no loose cmdlet args ride a raw script'
  end

  def test_the_node_routes_through_the_target_computer_key
    client = build_client
    answer_with(client, '[]')

    client.get_vm_states(computer_name: 'node-02')
    _kind, _script, options = client.recorded_shells.last

    assert_equal 'node-02', options[:_target_computer],
                 'the node rides the underscore-namespaced routing key'
  end

  # -- the decode maps the wire integer through the model's own enum ------------

  def test_the_wire_integers_map_through_the_single_enum_source
    client = build_client
    answer_with(client, <<~JSON)
      [{"Id": "#{GUID_A}", "State": 3}, {"Id": "#{GUID_B}", "State": 2}]
    JSON

    rows = client.get_vm_states

    assert_equal [{ id: GUID_A, state: :Off }, { id: GUID_B, state: :Running }], rows
    assert_equal :Off, Fog::Hyperv::Compute::Server::VM_STATE_ENUM_VALUES.invert[3],
                 'the map rides the model enum, not a second table'
  end

  def test_an_unnameable_state_answers_nil_never_a_crash
    client = build_client
    answer_with(client, %([{"Id": "#{GUID_A}", "State": 99}, {"Id": "#{GUID_B}"}]))

    rows = client.get_vm_states

    assert_equal [{ id: GUID_A, state: nil }, { id: GUID_B, state: nil }], rows,
                 'an unknown wire value and a missing one both answer nil'
  end

  def test_silence_and_nonsense_raise_the_service_error
    client = build_client
    answer_with(client, '')

    assert_raises(Fog::Hyperv::Errors::ServiceError) { client.get_vm_states }
    answer_with(client, 'not json')

    assert_raises(Fog::Hyperv::Errors::ServiceError) { client.get_vm_states }
  end

  # -- the mock mirrors the mapping ---------------------------------------------

  def test_the_mock_answers_the_same_rows_with_the_same_mapping
    mock = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')

    rows = mock.get_vm_states

    assert_equal 3, rows.size, 'the fixture carries three machines'
    assert_equal :Off, rows.first[:state], 'the fixture State 3 maps the same as the real decode'
    assert_equal :Running, rows[1][:state]
    assert_equal GUID_A, rows.first[:id]
  end
end
