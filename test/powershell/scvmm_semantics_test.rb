# frozen_string_literal: true

require 'test_helper'
require 'json'
require 'tmpdir'
require 'fileutils'
require 'timeout'
require 'fog/hyperv/compute/requests/remove_scvmm_vm'
require 'fog/hyperv/compute/requests/new_scvmm_vm'
require 'fog/hyperv/compute/requests/add_scvmm_vm_network_adapter'
require 'fog/hyperv/compute/requests/set_scvmm_vm_network_adapter'
require_relative '../support/recording_client'

# The SCVMM semantics harness EXECUTES the composed PowerShell instead of
# string-matching it: the real requests compose the bodies, the real envelope
# wraps them, and pwsh runs the result against stub cmdlets (test/powershell/
# stub_prelude.ps1) that answer fixture rows and record every binding. The
# string gates prove the fixed fragments SHIP; this proves they BEHAVE on
# $null, @(), empty/whitespace, and populated inputs — the checkpoint-count,
# rating-position, and blank-ref bug classes die here if they return. Where
# pwsh is absent the run skips honestly (the bin/lint-ps.ps1 posture).
class UnitScvmmPsSemanticsTest < Minitest::Test
  PRELUDE = File.join(__dir__, 'stub_prelude.ps1')
  PWSH = ENV['PWSH'] || (system('command -v pwsh > /dev/null 2>&1') ? 'pwsh' : nil)

  VM_ID = '416e49fd-28dd-413c-9743-aa3e69e4807d'
  SCVMM_ID = '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709'
  ADAPTER_ID = '3a4b5c6d-7e8f-4091-a2b3-c4d5e6f70819'

  def setup
    skip 'pwsh absent — the PowerShell semantics harness runs where pwsh exists' unless PWSH
    @client = TestSupport::RecordingClient.new(
      hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test',
      hyperv_management_mode: :scvmm
    )
    @workspace = Dir.mktmpdir('scvmm-ps-semantics')
    @fixtures = File.join(@workspace, 'fixtures.json')
    @call_log = File.join(@workspace, 'calls.log')
    File.write(@call_log, '')
  end

  def teardown
    FileUtils.remove_entry(@workspace) if @workspace
  end

  # ---- the harness seam -----------------------------------------------------

  def execute(script, fixtures)
    File.write(@fixtures, JSON.generate(fixtures))
    File.write(@call_log, '')
    harness = File.join(@workspace, 'harness.ps1')
    File.write(harness, "#{File.read(PRELUDE)}\n#{script}\n")
    env = { 'HV_SCVMM_FIXTURES' => @fixtures, 'HV_SCVMM_CALLLOG' => @call_log }
    Timeout.timeout(120) do
      IO.popen(env, [PWSH, '-NoProfile', '-File', harness], &:read)
    end
  end

  # The answer side rides the real decoder: a sentinel decodes to its fog
  # error, a success to the uncamelized row — the same seam the client uses.
  def answer(out)
    Fog::Hyperv::Utils::Scvmm.decode(Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(out, '', 0))
  end

  def calls
    File.read(@call_log).lines.map(&:chomp)
  end

  def calls_for(cmdlet)
    calls.grep(/\A#{Regexp.escape(cmdlet)}(?:\s|\z)/)
  end

  def vm_row(overrides = {})
    { 'VMId' => VM_ID, 'ID' => SCVMM_ID, 'Name' => 'vm-1', 'Status' => 'Off',
      'VMCheckpoints' => nil }.merge(overrides)
  end

  # ---- the checkpoint guard (the @($null) counting class) -------------------

  def test_the_checkpoint_guard_counts_null_and_empty_as_no_checkpoints
    [nil, []].each do |checkpoints|
      script = compose_script { @client.remove_scvmm_vm(id: SCVMM_ID, force: false, delete_vhd: true) }
      out = execute(script, 'Get-SCVirtualMachine' => [vm_row('VMCheckpoints' => checkpoints)])

      assert answer(out)[:removed]
      assert_equal 1, calls_for('Remove-SCVirtualMachine').size,
                   "checkpoints=#{checkpoints.inspect}: a chain that is not there must not refuse"
    end
  end

  def test_a_populated_checkpoint_chain_refuses_unless_forced
    populated = [{ 'Id' => 'ck-1' }]
    script = compose_script { @client.remove_scvmm_vm(id: SCVMM_ID) }
    out = execute(script, 'Get-SCVirtualMachine' => [vm_row('VMCheckpoints' => populated)])

    assert_raises(Fog::Hyperv::Errors::OperationRefused) { answer(out) }
    assert_empty calls_for('Remove-SCVirtualMachine')

    forced = compose_script { @client.remove_scvmm_vm(id: SCVMM_ID, force: true) }
    out = execute(forced, 'Get-SCVirtualMachine' => [vm_row('VMCheckpoints' => populated)])

    assert answer(out)[:removed]
  end

  def test_a_vm_miss_answers_the_sentinel_before_any_mutation
    script = compose_script { @client.remove_scvmm_vm(id: SCVMM_ID) }
    # The miss arrives as an empty answer AND as a section the fixtures omit.
    [{ 'Get-SCVirtualMachine' => [] }, {}].each do |fixtures|
      out = execute(script, fixtures)

      error = assert_raises(Fog::Errors::NotFound) { answer(out) }
      assert_includes error.message, SCVMM_ID
    end
    assert_empty calls_for('Remove-SCVirtualMachine')
  end

  # ---- the rating pre-step (the filter-position class) ----------------------

  def test_the_best_positively_rated_host_wins_the_rating
    script = compose_script { @client.new_scvmm_vm(**rating_intent) }
    out = execute(script, rating_fixtures(ratings: [{ 'Name' => 'host-a', 'Rating' => 0 },
                                                    { 'Name' => 'host-b', 'Rating' => 5 }]))

    refute answer(out)[:completed]
    creates = calls_for('New-SCVirtualMachine')

    assert_equal 1, creates.size
    assert_match(/VMHost=host-b/, creates.first, 'the 5-rated host outranks the 0-rated one')
  end

  def test_an_all_zero_rating_scope_refuses_instead_of_placing_on_a_disqualified_host
    script = compose_script { @client.new_scvmm_vm(**rating_intent) }
    out = execute(script, rating_fixtures(ratings: [{ 'Name' => 'host-a', 'Rating' => 0 }]))

    error = assert_raises(Fog::Errors::NotFound) { answer(out) }
    assert_includes error.message, 'no host rated suitable'
    assert_empty calls_for('New-SCVirtualMachine'),
                 'a 0-rated host is disqualified, not the fallback placement'
  end

  def rating_intent
    { name: 'vm-1', vm_template: 'template-1', path: 'C:\\VMs\\vm-1', cloud: 'cloud-1' }
  end

  def rating_fixtures(ratings:)
    {
      'Get-SCCloud' => [{ 'Name' => 'cloud-1', 'Id' => 'cloud-1',
                          'HostGroup' => [{ 'Id' => 'group-1' }] }],
      'Get-SCVMHostGroup' => [{ 'Name' => 'group-1', 'Id' => 'group-1' }],
      'Get-SCVMHost' => [{ 'Name' => 'host-a', 'Data' => { 'HostGroupID' => 'group-1' } },
                         { 'Name' => 'host-b', 'Data' => { 'HostGroupID' => 'group-1' } }],
      'Get-SCVMTemplate' => [{ 'Name' => 'template-1', 'Id' => 'template-1' }],
      'Get-SCVMHostRating' => ratings,
      'Get-SCVirtualMachine' => [vm_row]
    }
  end

  # ---- blank fabric refs (the blank-ref emission class) ---------------------

  def test_blank_fabric_refs_neither_resolve_nor_emit_wire_parameters
    [['', 'sub-1'], ['   ', nil]].each do |network, subnet|
      script = compose_script do
        @client.add_scvmm_vm_network_adapter(id: SCVMM_ID, vm_network: network, vm_subnet: subnet)
      end
      fixtures = {
        'Get-SCVirtualMachine' => [vm_row],
        'Get-SCVMNetwork' => [{ 'Id' => 'net-1', 'Name' => 'net-1' }],
        'Get-SCVMSubnet' => [{ 'Id' => 'sub-1', 'Name' => 'subnet-1' }]
      }
      out = execute(script, fixtures)
      answer(out)

      assert_empty calls_for('Get-SCVMNetwork'),
                   "the blank ref #{network.inspect} must resolve nothing — and emit nothing"
      adapter = calls_for('New-SCVirtualNetworkAdapter').first
      if subnet
        assert_match(/VMSubnet=sub-1/, adapter)
        refute_match(/VMNetwork=/, adapter)
      else
        refute_match(/VM(Subnet|Network)=/, adapter, 'both refs blank: no wire parameters ride')
      end
    end
  end

  def test_a_second_nic_does_not_inherit_the_first_nics_resolved_refs
    script = compose_script do
      @client.new_scvmm_vm(name: 'vm-1', vm_host: 'host-a', path: 'C:\\VMs\\vm-1',
                           vm_template: 'template-1',
                           network_adapters: [{ vm_subnet: 'sub-1' },
                                              { vm_network: 'net-2', vm_subnet: '' }])
    end
    fixtures = {
      'Get-SCVMTemplate' => [{ 'Name' => 'template-1', 'Id' => 'template-1' }],
      'Get-SCVMSubnet' => [{ 'Id' => 'sub-1', 'Name' => 'subnet-1' }],
      'Get-SCVMNetwork' => [{ 'Id' => 'net-2', 'Name' => 'net-2' }],
      'Get-SCVirtualMachine' => [vm_row]
    }
    out = execute(script, fixtures)
    answer(out)

    adapters = calls_for('New-SCVirtualNetworkAdapter')

    assert_equal 2, adapters.size
    assert_match(/VMSubnet=sub-1/, adapters[0])
    refute_match(/VMNetwork=/, adapters[0])
    assert_match(/VMNetwork=net-2/, adapters[1])
    refute_match(/VMSubnet=/, adapters[1],
                 "the blank second ref must not ride the first NIC's resolved subnet")
    assert_equal 1, calls_for('Get-SCVMSubnet').size, 'the blank ref resolves nothing'
  end

  # ---- the logical switch (the ADD verb's own fabric reference) ---------------

  def test_the_logical_switch_resolves_as_a_logical_switch_on_the_add
    script = compose_script do
      @client.add_scvmm_vm_network_adapter(id: SCVMM_ID, vm_network: 'net-1', logical_switch: 'sw-1')
    end
    fixtures = {
      'Get-SCVirtualMachine' => [vm_row],
      'Get-SCVMNetwork' => [{ 'Id' => 'net-1', 'Name' => 'net-1' }],
      'Get-SCLogicalSwitch' => [{ 'Id' => '8a7b6c5d-4e3f-4201-9283-a4b5c6d7e8f9', 'Name' => 'sw-1' }]
    }
    out = execute(script, fixtures)
    answer(out)

    assert_equal 1, calls_for('Get-SCLogicalSwitch').size
    adapter = calls_for('New-SCVirtualNetworkAdapter').first

    assert_match(/LogicalSwitch=8a7b6c5d/, adapter, 'the name resolves the row the id addresses')
    assert_empty calls_for('Get-SCLogicalNetwork'),
                 'a logical switch never resolves as a logical network — the mispass class dies here'
    refute_match(/LogicalNetwork=/, adapter)
  end

  def test_a_blank_logical_switch_ref_neither_resolves_nor_binds
    script = compose_script do
      @client.add_scvmm_vm_network_adapter(id: SCVMM_ID, vm_network: 'net-1', logical_switch: '  ')
    end
    fixtures = {
      'Get-SCVirtualMachine' => [vm_row],
      'Get-SCVMNetwork' => [{ 'Id' => 'net-1', 'Name' => 'net-1' }],
      'Get-SCLogicalSwitch' => [{ 'Id' => 'sw-1', 'Name' => 'sw-1' }]
    }
    out = execute(script, fixtures)
    answer(out)

    assert_empty calls_for('Get-SCLogicalSwitch'), 'the blank ref resolves nothing — and emits nothing'
    refute_match(/LogicalSwitch=/, calls_for('New-SCVirtualNetworkAdapter').first)
  end

  # ---- the resolution guards (the miss-sentinel class) ----------------------

  def test_a_ref_the_fabric_does_not_name_refuses_before_the_adapter_verb
    script = compose_script { @client.add_scvmm_vm_network_adapter(id: SCVMM_ID, vm_network: 'net-9') }
    out = execute(script, 'Get-SCVirtualMachine' => [vm_row], 'Get-SCVMNetwork' => [])

    error = assert_raises(Fog::Errors::NotFound) { answer(out) }
    assert_includes error.message, 'VM network'
    assert_empty calls_for('New-SCVirtualNetworkAdapter')
  end

  def test_a_ref_resolves_by_name_or_id
    script = compose_script { @client.add_scvmm_vm_network_adapter(id: SCVMM_ID, vm_network: 'net-1') }
    out = execute(script, 'Get-SCVirtualMachine' => [vm_row],
                          'Get-SCVMNetwork' => [{ 'Id' => '9e8d7c6b-5a49-4837-2c1b-0a9f8e7d6c5b',
                                                  'Name' => 'net-1' }])
    answer(out)

    adapter = calls_for('New-SCVirtualNetworkAdapter').first

    assert_match(/VMNetwork=9e8d7c6b/, adapter, 'the name resolves the row the id addresses')
  end

  def test_the_edit_body_resolves_only_the_named_refs_and_edits_the_resolved_adapter
    script = compose_script do
      @client.set_scvmm_vm_network_adapter(id: SCVMM_ID, network_adapter_id: ADAPTER_ID,
                                           vm_network: 'net-1', vm_subnet: '')
    end
    out = execute(script, 'Get-SCVirtualMachine' => [vm_row],
                          'Get-SCVirtualNetworkAdapter' => [{ 'Id' => ADAPTER_ID, 'Name' => 'nic-1' }],
                          'Get-SCVMNetwork' => [{ 'Id' => '9e8d7c6b-5a49-4837-2c1b-0a9f8e7d6c5b',
                                                  'Name' => 'net-1' }])
    answer(out)

    assert_empty calls_for('Get-SCVMSubnet'), 'the blank subnet ref resolves nothing'
    edit = calls_for('Set-SCVirtualNetworkAdapter').first

    assert_match(/Adapter=#{ADAPTER_ID}/, edit)
    assert_match(/VMNetwork=9e8d7c6b/, edit)
    refute_match(/VMSubnet=/, edit)
  end

  private

  # The composed envelope: the real request composes the body and the real
  # wrapper wraps it; the recording client captures the script text verbatim.
  def compose_script
    @client.exec_answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('{}', '', 0)
    yield
    script = @client.recorded_shells.last[1]

    refute_nil script, 'the request composed no script'
    script
  end
end
