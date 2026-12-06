# frozen_string_literal: true

require 'test_helper'
require_relative '../../support/recording_client'

# The recorded seam must reject what the real transport rejects: a raw script
# handed loose cmdlet arguments (they would silently vanish), while
# underscore-namespaced options and genuine cmdlet sources pass through.
class UnitRecordingClientGuardTest < Minitest::Test
  def setup
    @client = TestSupport::RecordingClient.new(
      hyperv_endpoint: 'http://recorded.invalid:5985/wsman'
    )
  end

  def test_a_raw_script_with_loose_cmdlet_arguments_is_refused
    error = assert_raises(ArgumentError) do
      @client.run_cmd('$x = 1', computer_name: 'node1')
    end
    assert_includes error.message, 'route nodes with _target_computer:'
    assert_empty @client.recorded_shells
  end

  def test_a_raw_script_with_underscore_options_is_recorded
    @client.run_cmd('$x = 1', _target_computer: 'node1', _skip_json: true)

    assert_equal [[:run_cmd, '$x = 1', { _target_computer: 'node1', _skip_json: true }]],
                 @client.recorded_shells
  end

  def test_a_cmdlet_source_with_loose_arguments_is_recorded
    @client.run_cmd('Get-VM', computer_name: 'node1')

    assert_equal [[:run_cmd, 'Get-VM', { computer_name: 'node1' }]],
                 @client.recorded_shells
  end

  def test_a_list_entry_pairing_a_raw_script_with_loose_arguments_is_refused
    assert_raises(ArgumentError) do
      @client.run_cmdlist([['$x = 1', { computer_name: 'node1' }]])
    end
    assert_empty @client.recorded_shells
  end
end
