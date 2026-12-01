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

# The model path: setting is_legacy=false on a loaded legacy adapter and
# saving must run the compound, retire the dead identity, and keep every
# pending write (switch, MAC) aimed at the adapter the compound answered —
# without inventing writes the caller never made.
class UnitNicConvertModelPathTest < Minitest::Test
  # Records what the model dispatches; each writer answers the shape fog
  # would merge back. The convert answers a synthetic adapter under a NEW id.
  class RecordingNicService
    attr_reader :calls
    attr_accessor :convert_row

    def initialize
      @calls = []
      @convert_row = {
        id: 'NEW-1', name: 'Network Adapter', mac_address: '000000000000',
        is_legacy: false, dynamic_mac_address_enabled: true, switch_name: nil,
        management_os: false, vm_name: 'HOST01.example.com'
      }
    end

    %i[convert set connect disconnect rename].each do |verb|
      define_method :"#{verb}_vm_network_adapter" do |**args|
        @calls << [verb, args]
        verb == :convert ? convert_row : {}
      end
    end

    def get_vm_network_adapter_vlan(**_args)
      {}
    end
  end

  def loaded_legacy(service, **over)
    Fog::Hyperv::Compute::NetworkAdapter.new(**{
      service: service,
      id: 'OLD-1',
      vm_id: 'VM-1',
      computer_name: 'HOST01.example.com',
      is_management_os: false,
      name: 'Legacy Network Adapter',
      is_legacy: true,
      connected: false,
      dynamic_mac_address_enabled: true,
      mac_address: Fog::Hyperv::Compute::NetworkAdapter::NIC_FALLBACK_MAC,
      ip_addresses: []
    }.merge(over))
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
    assert_equal false, nic.dynamic_mac_address_enabled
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
