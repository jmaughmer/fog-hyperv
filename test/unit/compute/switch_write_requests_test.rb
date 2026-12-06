# frozen_string_literal: true

require 'test_helper'

require_relative '../../support/recording_client'

require 'fog/hyperv/compute/requests/rename_vm_switch'
require 'fog/hyperv/compute/requests/remove_vm_switch'
require 'fog/hyperv/compute/requests/set_vm_switch'

# The three VMSwitch writes used to run their cmdlet bare: _by_id never
# reaches a cmdlet as a parameter (build_pscall consumes it into a
# post-cmdlet Where-Object), -Name is mandatory in every parameter set, and
# none of the three accepts -Id — so every invocation failed parameter
# binding on a real host and the Where-Object was unreachable decoration.
# The target now rides as the piped object: Get-VMSwitch filtered by Id,
# then $Switch | the write — the shape the NIC family has always ridden.
class UnitSwitchWriteRequestsTest < Minitest::Test
  SWITCH_ID = 'DFF9D5BD-A474-4C3A-A00C-1F4DEB9E63A7'

  def setup
    @client = TestSupport::RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
  end

  def commands
    @client.recorded_shells.first[1]
  end

  def test_rename_pipes_the_filtered_switch_into_the_write
    @client.rename_vm_switch(computer_name: 'NODE2', id: SWITCH_ID, new_name: 'Fabric A')

    assert_equal ['$Switch = Get-VMSwitch', { _by_id: SWITCH_ID }], commands[0]
    assert_equal ['$Switch | Rename-VMSwitch', { new_name: 'Fabric A' }], commands[1]
    assert @client.recorded_shells.first[2][:skip_json], 'the rename asks for no JSON tail'
  end

  def test_remove_pipes_the_filtered_switch_into_the_write
    @client.remove_vm_switch(computer_name: 'NODE2', id: SWITCH_ID)

    assert_equal ['$Switch = Get-VMSwitch', { _by_id: SWITCH_ID }], commands[0]
    assert_equal ['$Switch | Remove-VMSwitch', { force: true }], commands[1]
    assert @client.recorded_shells.first[2][:skip_json], 'the remove asks for no JSON tail'
  end

  def test_set_pipes_the_filtered_switch_into_the_write_and_keeps_the_json_tail
    @client.set_vm_switch(computer_name: 'NODE2', id: SWITCH_ID, notes: 'x', _return_fields: %i[name notes])

    assert_equal ['$Switch = Get-VMSwitch', { _by_id: SWITCH_ID }], commands[0]
    assert_equal ['$Switch | Set-VMSwitch', { passthru: true, notes: 'x', _return_fields: %i[name notes] }],
                 commands[1]
    refute @client.recorded_shells.first[2][:skip_json],
           'the set answer merges back — the JSON tail rides'
  end
end
