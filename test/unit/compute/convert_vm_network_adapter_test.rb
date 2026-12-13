# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/utils/nic_convert'
require 'fog/hyperv/utils/boot_order'
require 'fog/hyperv/compute/models/network_adapter'
require 'fog/hyperv/compute/requests/convert_vm_network_adapter'
require_relative '../../support/recording_nic_service'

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
      # The real pipeline decodes the last command's JSON into rows; the fake
      # answers through the same decoder so requests see the production shape.
      Fog::Hyperv::Utils::BootOrder.decode(Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(@verdict, '', 0))
    end
  end

  VM_ID = '1c51c4ee-df90-4cee-a9f7-218888711248'
  NIC_ID = '7f2b2a3d-0d5c-4b52-8f0a-3b41e1e1f9e2'

  ROW_JSON = '[{"Id":"7f2b2a3d-0d5c-4b52-8f0a-3b41e1e1f9e2","Name":"Network Adapter",' \
             '"MacAddress":"00155D014700","IsLegacy":false,"DynamicMacAddressEnabled":false,' \
             '"SwitchName":"External","VMName":"host.example.com"}]'

  def setup
    @client = RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
  end

  def call(switch_name: nil)
    @client.convert_vm_network_adapter(vm_id: VM_ID, id: NIC_ID,
                                       computer_name: 'NODE1', switch_name: switch_name)
  end

  def script
    commands, = @client.list_calls.last
    commands.map { |command, _args| command }.join("\n")
  end

  def test_the_convert_rides_one_call_through_the_holding_node
    @client.verdict = ROW_JSON
    call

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
    refute row[:is_legacy]
    assert_equal 'External', row[:switch_name]
  end

  def test_the_guards_run_before_anything_mutates
    call

    assert_includes script, 'no network adapter with id',
                    'an id the machine does not carry is refused, not silently skipped'
    assert_includes script, "$VM.State.ToString() -ne 'Off'",
                    'a legacy adapter cannot come off a running machine'
    assert_operator script.index('no network adapter with id'), :<, script.index('Remove-VMNetworkAdapter')
    assert_operator script.index("$VM.State.ToString() -ne 'Off'"), :<, script.index('Remove-VMNetworkAdapter'),
                    'a refused convert has changed nothing'
  end

  def test_an_already_synthetic_adapter_answers_itself_untouched
    call

    synthetic_at = script.index('$FogResult = $FogNic')

    refute_nil synthetic_at
    assert_operator synthetic_at, :<, script.index('if ($FogNic.IsLegacy) {'),
                    'the idempotent branch parks the found adapter as the answer'
    assert_operator script.index('if ($FogNic.IsLegacy) {'), :<, script.index('Remove-VMNetworkAdapter'),
                    'the convert work is inside the legacy branch, before the first write'
    refute_includes script, 'return',
                    'no early return: the row is read by the pipeline, not rendered in-script'
  end

  def test_a_materialized_static_mac_is_carried_and_a_dynamic_one_left_dynamic
    call

    assert_includes script, "$fogMac -ne '000000000000' -and -not $FogNic.DynamicMacAddressEnabled",
                    'only a MAC the host actually pinned rides across as -StaticMacAddress'
    assert_includes script, "$fogArgs['StaticMacAddress'] = $fogKeep"
    assert_includes script, "$fogArgs['DynamicMacAddress'] = $true",
                    'the zero address stays dynamic for the host flow to pin later'
  end

  def test_the_switch_carries_from_the_caller_or_the_old_adapter
    call(switch_name: "Ext 42'b")

    assert_includes script, "'Ext 42''b'",
                    'a caller-named switch rides single-quoted and quote-escaped'
    refute_includes script, "'Ext 42'b'",
                    'the raw quote-uncorrected literal must never reach the script'

    call

    assert_includes script, '$fogSwitch = if ($FogNic.SwitchName) { $FogNic.SwitchName } else { $null }',
                    'with no caller name, the switch the legacy adapter hung on is reused'
  end

  def test_hostile_input_never_reaches_double_quoted_expansion
    hostile = Fog::Hyperv::Utils::NicConvert.build_script(id: "Microsoft:1'$(calc)", switch_name: "Corp's Switch")

    assert_includes hostile, "'Corp''s Switch'", 'the switch rides as a single-quoted literal'
    refute_includes hostile, "Corp's Switch", 'the quote-uncorrected name is never embedded'
    refute_includes hostile, 'throw "convert_vm_network_adapter refuses: this machine has no network adapter',
                    'the id rides inside a single-quoted throw so $(...) cannot expand'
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

  def test_the_answer_rides_the_same_read_pipeline_as_get_vm_network_adapter
    call

    commands, = @client.list_calls.first

    assert_equal '$FogResult', commands.last.first,
                 'the script leaves the answer in $FogResult and the standard pipeline reads it'
    wanted = Fog::Hyperv::Compute::NetworkAdapter.attributes - %i[vlan_setting]

    assert_equal({ _return_fields: wanted }, commands.last.last,
                 'the row is read with the get_vm_network_adapter fields, minus the has-one association')
    refute_includes commands.last.last[:_return_fields], :vlan_setting
  end

  def test_vlan_and_guard_settings_are_read_before_the_legacy_adapter_comes_off
    call

    assert_operator script.index('$fogVlan = $FogNic | Get-VMNetworkAdapterVlan'), :>,
                    script.index('$null -eq $FogNic'),
                    'the VLAN read happens after the id is proven to exist'
    assert_operator script.index('$fogVlan = $FogNic | Get-VMNetworkAdapterVlan'), :>,
                    script.index("$VM.State.ToString() -ne 'Off'"),
                    'and after the machine is proven Off: both guards precede any read that follows them'
    assert_operator script.index('$fogVlan = $FogNic | Get-VMNetworkAdapterVlan'), :<,
                    script.index('Remove-VMNetworkAdapter'),
                    'the carried configuration is captured before the adapter it describes is gone'
    assert_includes script, "[string]$FogNic.$fogG -ne 'Off'",
                    'only non-default guard settings are captured and re-applied'
    assert_includes script, "if ($fogLegacy -and $fogKey -eq 'AllowTeaming') { continue }",
                    'the legacy cmdlet set has no -AllowTeaming; the restore must not pass it'
  end

  def test_the_add_is_guarded_and_the_new_adapter_gets_vlan_then_guards
    call

    assert_operator script.index('try {'), :<, script.index('Add-VMNetworkAdapter @fogArgs'),
                    'the add runs inside a try so a half-created adapter is still handled'
    assert_operator script.index('Add-VMNetworkAdapter @fogArgs'), :<, script.index('catch { $fogAddFail'),
                    'a raising add is remembered, not thrown past the verdict'
    assert_includes script, "if ($FogOldName) { $fogArgs['Name'] = $FogOldName }",
                    'the legacy adapter\'s name rides onto the synthetic one, so the machine\'s ' \
                    'adapters keep the names the host knew them by'
    assert_operator script.index("if ($FogOldName) { $fogArgs['Name'] = $FogOldName }"), :<,
                    script.index('Add-VMNetworkAdapter @fogArgs'),
                    'the name is placed before the add that consumes it'
    # The carried writes ride the fresh re-read, not the possibly-stale
    # -Passthru object: the same loop the legacy restore runs.
    assert_operator script.index('$_.Id -eq $FogNew.Id'), :<, script.index('& $fogApplyVlan $fogFresh'),
                    'the fresh read happens before the VLAN apply'
    assert_operator script.index('& $fogApplyVlan $fogFresh'), :<, script.index('& $fogApplyGuards $fogFresh $false'),
                    'VLAN then guards, in that order, on the fresh object'
    assert_includes script, 'if ($fogTry -ge 3) { throw $fogApplyErr }',
                    'the forward carry retry is bounded and its last error is not lost'
  end

  def test_the_verdict_verifies_every_vlan_shape_and_the_restore_fails_honestly
    call

    %w[AccessVlanId NativeVlanId AllowedVlanIdListString PrivateVlanMode PrimaryVlanId
       SecondaryVlanId SecondaryVlanIdListString].each do |property|
      assert_includes script, property, "the VLAN verdict must compare #{property}"
    end
    assert_includes script, "'Isolated'", 'the PVLAN arm is named explicitly; no default hides a new mode'
    refute_includes script, 'default {', 'no default branch: an unknown mode must not silently pass'

    assert_includes script, '$fogCarryErr = $null'
    # The restore-side carry is the LAST occurrence: the forward carry in the
    # add half rides the same variable names earlier in the script.
    restore_carry = script.rindex('& $fogApplyVlan $fogFresh')

    assert_operator restore_carry, :>, script.index('catch { $fogRestoreErr = $_.Exception.Message }'),
                    'the carry runs outside the re-add try: a failed carry is reported, not lost'
    assert_includes script, 'answered nothing for the legacy adapter',
                    'a re-add that answers nothing counts as a failed restore'
    assert_includes script, 'but its VLAN or security settings could not be re-applied'
    assert_operator restore_carry, :<, script.index('& $fogApplyGuards $fogFresh $true')
  end

  def test_the_restore_re_reads_the_restored_adapter_before_the_carry
    call

    # The -Passthru object goes stale for Set- calls on some hosts ("object was
    # not found"), so the carry must run against a freshly read adapter, and a
    # failing carry must retry against another fresh read instead of giving up.
    assert_includes script, '$_.Id -eq $fogRestored.Id',
                    'the restore re-reads the adapter by Id instead of trusting the -Passthru object'
    restore_reread = script.index('$_.Id -eq $fogRestored.Id')

    assert_operator restore_reread, :<, script.index('& $fogApplyVlan $fogFresh', restore_reread),
                    'the fresh read happens before the VLAN apply'
    assert_includes script, 'if ($fogTry -ge 3) { break }',
                    'the carry retry is bounded: the restore loop cannot run away'
    refute_includes script, '& $fogApplyVlan $fogRestored',
                    'nothing re-applies through the possibly-stale -Passthru object'
    assert_includes script, "if ($FogOldName) { $fogRA['Name'] = $FogOldName }",
                    'the restored legacy adapter comes back with its own name'
  end

  def test_a_host_that_answers_no_row_is_refused_not_silently_nil
    @client.verdict = ''

    assert_raises Fog::Errors::NotFound do
      call
    end
  end

  # The retry loop that works around stale -Passthru objects must clear the
  # carry error on success: attempt 1 failing and attempt 2 landing used to
  # leave $fogCarryErr set, and the restore report named a failure that had
  # already been repaired.
  def test_a_successful_retry_clears_the_carry_error
    @client.verdict = ROW_JSON
    call

    reset_at = script.index('$fogCarryErr = $null')

    assert reset_at, 'the retry loop clears the carry error on success'

    err_set_at = script.index('$fogCarryErr = $_.Exception.Message')

    assert_operator reset_at, :<, err_set_at, 'the reset rides the try, the assignment the catch'

    success_break_at = script.index('break', reset_at)

    assert_operator reset_at, :<, success_break_at, 'the reset precedes the success break'
  end
  # rubocop:enable Minitest/MultipleAssertions
end

# The model path: setting is_legacy=false on a loaded legacy adapter and
# saving must run the compound, retire the dead identity, and keep every
# pending write (switch, MAC) aimed at the adapter the compound answered —
# without inventing writes the caller never made.
class UnitNicConvertModelPathTest < Minitest::Test
  RecordingNicService = TestSupport::RecordingNicService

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

  # rubocop:disable Minitest/MultipleAssertions
  def test_converting_a_loaded_legacy_adapter_runs_the_compound_alone_and_moves_the_identity
    service = RecordingNicService.new
    nic = loaded_legacy(service)
    nic.is_legacy = false
    nic.update

    assert_equal [:convert], verbs(service),
                 'the shape change is the compound; nothing else may fire behind the caller'
    assert_equal({ computer_name: 'HOST01.example.com', vm_id: 'VM-1', id: 'OLD-1', switch_name: nil },
                 args_for(service, :convert))
    assert_equal 'NEW-1', nic.id
    refute nic.is_legacy
  end

  def test_pending_writes_survive_the_convert_and_aim_at_the_new_adapter
    service = RecordingNicService.new
    service.convert_row[:switch_name] = 'External'
    nic = loaded_legacy(service)
    nic.is_legacy = false
    nic.switch_name = 'External'
    nic.dynamic_mac_address_enabled = false
    nic.mac_address = '00155D014700'
    nic.update

    assert_equal 'External', args_for(service, :convert)[:switch_name],
                 'the compound is told the switch so it carries it in its own shell'
    refute_includes verbs(service), :connect,
                    'the compound connected and read back the switch; a second connect is waste'
    set = args_for(service, :set)

    refute_nil set, 'the pending static MAC must still be written'
    assert_equal 'NEW-1', set[:id], 'the old adapter id is gone; Set follows the answered one'
    assert_equal '00155D014700', set[:static_mac_address]
    assert_equal '00155D014700', nic.mac_address, 'the row MAC must not squash the requested MAC'
    refute nic.dynamic_mac_address_enabled
  end

  def test_a_rename_through_the_convert_targets_the_new_adapter
    service = RecordingNicService.new
    nic = loaded_legacy(service)
    nic.is_legacy = false
    nic.name = 'provision-nic'
    nic.update

    assert_equal %i[convert rename], verbs(service)
    assert_equal 'NEW-1', args_for(service, :rename)[:id]
    assert_equal 'provision-nic', args_for(service, :rename)[:new_name]
  end

  def test_a_requested_disconnect_survives_the_switch_the_convert_carried
    service = RecordingNicService.new
    service.convert_row[:switch_name] = 'OldSwitch'
    nic = loaded_legacy(service, switch_name: 'OldSwitch', connected: true)
    nic.is_legacy = false
    nic.switch_name = nil
    nic.update

    assert_nil args_for(service, :convert)[:switch_name],
               'no switch was requested; the script carries the old one and the disconnect stands'
    disconnect = args_for(service, :disconnect)

    refute_nil disconnect
    assert_equal 'NEW-1', disconnect[:id]
  end

  def test_a_synthetic_adapter_refuses_to_be_made_legacy
    service = RecordingNicService.new
    nic = loaded_legacy(service, is_legacy: false, name: 'Network Adapter')
    nic.is_legacy = true

    error = assert_raises(RuntimeError) { nic.update }
    assert_match(/cannot be converted to legacy/, error.message)
    assert_empty service.calls
  end

  def test_the_management_os_adapter_refuses_any_convert
    service = RecordingNicService.new
    nic = loaded_legacy(service, is_management_os: true, vm_id: nil)
    nic.is_legacy = false

    error = assert_raises(RuntimeError) { nic.update }
    assert_match(/management OS/, error.message)
    assert_empty service.calls
  end

  def test_a_rowless_answer_keeps_the_reported_mac_and_an_empty_one_still_normalizes
    service = RecordingNicService.new
    nic = loaded_legacy(service, is_legacy: false, name: 'Network Adapter', mac_address: '00155D014700')

    nic.send(:merge_attributes, name: 'renamed')

    assert_equal '00155D014700', nic.mac_address, 'an absent mac is not an answer; keep the reported one'

    nic.send(:merge_attributes, mac_address: '')

    assert_equal Fog::Hyperv::Compute::NetworkAdapter::NIC_FALLBACK_MAC, nic.mac_address,
                 'the node answering an empty mac still normalizes'
  end
  # rubocop:enable Minitest/MultipleAssertions
end
