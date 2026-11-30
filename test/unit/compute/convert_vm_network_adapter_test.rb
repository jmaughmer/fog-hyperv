# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/utils/nic_convert'
require 'fog/hyperv/compute/requests/convert_vm_network_adapter'

# The NIC convert compound: take a legacy adapter off the machine and put a
# synthetic one in its place in ONE shell, because the driver that drives a
# legacy adapter (the tulip family) is gone from enterprise Linux installers
# and a machine booted from media sees no network through one. These tests
# pin the compound's promises:
#
#   one batched call, aimed through the holding node like every other
#   machine-touching compound;
#
#   guards first (adapter exists, is legacy, machine Off) so a refused
#   convert has changed nothing, and an already synthetic adapter answers as
#   itself without touching the machine;
#
#   identity carried: a materialized static MAC is re-pressed onto the new
#   adapter while an unmaterialized one stays dynamic for the host flow to
#   pin later; the switch carries from the caller or the old adapter;
#
#   the read-back/restore contract: a read-back that disagrees removes the
#   synthetic adapter, re-adds the legacy one best-effort, and raises naming
#   both facts;
#
#   the answer is the converted adapter in get_vm_network_adapter's row shape.
class UnitConvertVmNetworkAdapterTest < Minitest::Test
  # The OfflineClient shape: connect dials nothing and run_cmdlist is recorded.
  class RecordingClient < Fog::Hyperv::Compute::Real
    attr_reader :list_calls
    attr_accessor :verdict

    def initialize(options)
      @list_calls = []
      # A converted adapter row by default: this request refuses an empty answer,
      # so the script-inspection tests need a verdict that survives the decode.
      @verdict = ROW_JSON
      super
    end

    private

    def connect(_endpoint = nil)
      @connection = Struct.new(:logger).new(Struct.new(:level).new(nil))
    end

    def run_cmdlist(commands, **options)
      @list_calls << [commands, options]
      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(@verdict, '', 0)
    end
  end

  VM_ID = '1c51c4ee-df90-4cee-a9f7-218888711248'
  NIC_ID = '7f2b2a3d-0d5c-4b52-8f0a-3b41e1e1f9e2'

  ROW_JSON = '[{"Id":"7f2b2a3d-0d5c-4b52-8f0a-3b41e1e1f9e2","Name":"Network Adapter",' \
             '"MacAddress":"00155D014700","IsLegacy":false,"DynamicMacAddressEnabled":false,' \
             '"SwitchName":"External","ManagementOS":false,"VMName":"host.example.com"}]'

  def setup
    @client = RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
  end

  def call(switch_name: nil)
    @client.convert_vm_network_adapter(vm_id: VM_ID, id: NIC_ID,
                                       computer_name: 'NODE1', switch_name: switch_name)
  end

  def script
    commands, = @client.list_calls.first
    commands.map { |command, _args| command }.join("\n")
  end

  # rubocop:disable Minitest/MultipleAssertions
  def test_the_convert_rides_one_call_through_the_holding_node
    @client.verdict = ROW_JSON
    row = call

    assert_equal 1, @client.list_calls.size,
                 'take-off and re-add share one script: split calls leave a window ' \
                 'where the machine has no adapter at all'
    commands, options = @client.list_calls.first
    assert_equal({ id: VM_ID }, commands.first.last)
    assert_equal 'NODE1', options[:target_computer],
                 'a clustered machine is converted THROUGH its holding node'
    assert_includes script, 'Remove-VMNetworkAdapter'
    assert_includes script, 'Add-VMNetworkAdapter @fogArgs -Passthru'
  end

  def test_the_answer_is_the_converted_adapter_row
    @client.verdict = ROW_JSON
    row = call

    assert_equal NIC_ID, row[:id]
    assert_equal '00155D014700', row[:mac_address]
    assert_equal false, row[:is_legacy]
    assert_equal 'External', row[:switch_name]
  end

  def test_the_guards_run_before_anything_mutates
    call

    assert_includes script, 'no network adapter with id',
                    'an id the machine does not carry is refused, not silently skipped'
    assert_includes script, %q{$VM.State.ToString() -ne 'Off'},
                    'a legacy adapter cannot come off a running machine'
    assert_operator script.index('no network adapter with id'), :<, script.index('Remove-VMNetworkAdapter')
    assert_operator script.index(%q{$VM.State.ToString() -ne 'Off'}), :<, script.index('Remove-VMNetworkAdapter'),
                    'a refused convert has changed nothing'
  end

  def test_an_already_synthetic_adapter_answers_itself_untouched
    call

    synthetic_at = script.index('-not $FogNic.IsLegacy')
    refute_nil synthetic_at
    assert_operator synthetic_at, :<, script.index('Remove-VMNetworkAdapter'),
                    'the idempotent branch renders rows and returns before the first write'
  end

  def test_a_materialized_static_mac_is_carried_and_a_dynamic_one_left_dynamic
    call

    assert_includes script, %q{$fogMac -ne '000000000000' -and -not $FogNic.DynamicMacAddressEnabled},
                    'only a MAC the host actually pinned rides across as -StaticMacAddress'
    assert_includes script, %q{$fogArgs['StaticMacAddress'] = $fogKeep}
    assert_includes script, %q{$fogArgs['DynamicMacAddress'] = $true},
                    'the zero address stays dynamic for the host flow to pin later'
  end

  def test_the_switch_carries_from_the_caller_or_the_old_adapter
    call(switch_name: "Ext 42'b")
    assert_includes script, %q{'Ext 42''b'},
                    'a caller-named switch rides single-quoted and quote-escaped'

    call
    assert_includes script, 'elseif ($FogNic.SwitchName)',
                    'with no caller name, the switch the legacy adapter hung on is reused'
  end

  def test_the_read_back_restore_contract_survives_a_disagreement
    call

    assert_includes script, '$VM | Get-VMNetworkAdapter | Where-Object { $_.Id -eq $FogNew.Id }',
                    'the new adapter is proven by reading it back by Id, not by the Passthru object'
    assert_includes script, 'the read-back MAC $($fogBack.MacAddress) is not the carried'
    assert_includes script, 'Add-VMNetworkAdapter @fogRA',
                    'a disagreement puts the legacy adapter back before raising'
    assert_includes script, 'RESTORING THE LEGACY ADAPTER ALSO FAILED',
                    'a failed restore is named in the raise on top of the original wrong answer'
  end

  def test_the_rows_carry_every_field_the_model_reads
    call

    %w[Id Name MacAddress IsLegacy DynamicMacAddressEnabled SwitchName ManagementOS VMName].each do |field|
      assert_includes script, "#{field} =", "the row must carry #{field} for merge_attributes"
    end
  end

  def test_a_host_that_answers_no_row_is_refused_not_silently_nil
    @client.verdict = ''

    assert_raises Fog::Hyperv::Compute::NotFound do
      call
    end
  end
  # rubocop:enable Minitest/MultipleAssertions
end
