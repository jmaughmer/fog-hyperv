# frozen_string_literal: true

require 'test_helper'
require 'fog/hyperv/compute/models/vhd'
require 'fog/hyperv/compute/requests/set_vm_dvd_drive'
require_relative '../../support/recording_client'
require_relative '../../support/winrm_budget_helper'

# S13 wired up: the budget helper and its frozen BUDGETS existed, but no test
# loaded or called them, so a shell-count regression could still ship green
# (the exact silence ListingPipeline's ~45 s standalone read and destroy_vm's
# 1 + 2D CSV reads shipped through). These tests put real request/model code
# behind the frozen ceilings on the promoted RecordingClient, so widening a
# budget means changing this file with a measured note, not silently.
class UnitWinRmBudgetTest < Minitest::Test
  include WinRmBudgetHelper

  VM_ID = '1c51c4ee-df90-4cee-a9f7-218888711248'
  DVD_ID = 'Microsoft:416E49FD-28DD-413C-9743-AA3E69E4807D\\33972D26-7EE4-49E8-8C11-C5F761133946\\0\\1\\D'
  DISK = 'C:\\ClusterStorage\\Volume1\\web1\\disk1.vhdx'

  def setup
    @client = TestSupport::RecordingClient.new(
      hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
      hyperv_username: 'test',
      hyperv_password: 'test'
    )
  end

  # ---- the helper itself ------------------------------------------------

  def test_the_helper_names_the_budget_it_crossed
    error = assert_raises Minitest::Assertion do
      assert_max_winrm_calls(@client, max_shells: 0) { @client.run_cmd('Get-VM') }
    end
    assert_includes error.message, 'WinRM shell budget exceeded: 1 > 0'
  end

  def test_the_helper_hands_back_the_blocks_value
    assert_equal :payload, assert_max_winrm_calls(@client, max_shells: 1) { :payload }
  end

  def test_wql_rides_its_own_ledger_not_the_shell_ledger
    assert_max_winrm_calls(@client, max_shells: 0, max_wql: 1) do
      @client.run_wql('SELECT * FROM Msvm_ComputerSystem')
    end
    assert_empty @client.recorded_shells
    assert_equal 1, @client.recorded_wql.size
  end

  # ---- BUDGETS[:vhd_destroy] ---------------------------------------------

  # The scan, the delete and the empty-folder cleanup ride ONE script in ONE
  # shell — splitting them again (the pre-fog-14 shape) costs two and goes
  # red here. O(1) by construction: the disk path never enters the count.
  def test_vhd_destroy_costs_exactly_one_shell_and_no_wql
    vhd = Fog::Hyperv::Compute::Vhd.new(
      service: @client,
      vm: Struct.new(:name).new('web1'),
      path: DISK,
      computer_name: 'HV-NODE1'
    )

    assert assert_max_winrm_calls(@client, **WinRmBudgetHelper::BUDGETS[:vhd_destroy]) { vhd.destroy }
    assert_equal 1, @client.recorded_shells.size, 'one shell — scan, delete and cleanup in one script'
    assert_empty @client.recorded_wql
  end

  # ---- BUDGETS[:dvd_drive_update] -----------------------------------------

  # The write's own shell carries the fresh re-read: Set-VMDvdDrive -Passthru
  # answers the BEFORE state (measured), and a caller that wanted the after
  # state used to open a second shell for a Get. The request closes its list
  # with that read instead, so one call is the whole update.
  def test_the_dvd_drive_write_costs_exactly_one_shell_carrying_its_own_reread
    @client.answer = { id: DVD_ID, vm_id: VM_ID, controller_number: 1 }

    assert_max_winrm_calls(@client, **WinRmBudgetHelper::BUDGETS[:dvd_drive_update]) do
      @client.set_vm_dvd_drive(id: DVD_ID, vm_id: VM_ID, computer_name: 'HV-NODE1',
                               path: 'C:\\ISO\\boot.iso')
    end

    assert_equal 1, @client.recorded_shells.size, 'the re-read rides the write shell; a second one goes red'
    commands = @client.recorded_shells.first[1]
    assert_includes commands[2][0], 'Set-VMDvdDrive'
    assert_includes commands[3][0], 'Get-VMDvdDrive',
                    'the list must close with the fresh read the model merges'
  end
end
