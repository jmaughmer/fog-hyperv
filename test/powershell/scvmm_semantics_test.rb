# frozen_string_literal: true

require 'test_helper'
require 'json'
require 'tmpdir'
require 'fileutils'
require 'timeout'
require 'fog/hyperv/compute/requests/remove_scvmm_vm'
require 'fog/hyperv/compute/requests/new_scvmm_vm'
require 'fog/hyperv/compute/requests/get_scvmm_job'
require 'fog/hyperv/compute/requests/get_scvmm_fabric'
require 'fog/hyperv/compute/requests/get_scvmm_vm_states'
require 'fog/hyperv/compute/requests/get_scvmm_vm_network_adapters'
require 'fog/hyperv/compute/requests/add_scvmm_vm_network_adapter'
require 'fog/hyperv/compute/requests/set_scvmm_vm_network_adapter'
require 'fog/hyperv/compute/requests/set_scvmm_vm'
require 'fog/hyperv/compute/requests/finish_scvmm_vm'
require 'fog/hyperv/compute/requests/edit_scvmm_vm_devices'
require 'fog/hyperv/compute/requests/refresh_scvmm_vm'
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
  # The picker's fixture range: 256 addresses inside one OUI block.
  PICK_RANGE_START = 0x00155D000000
  PICK_RANGE_END = 0x00155D0000FF
  # The finisher/placement fixtures' identities.
  CLOUD_ID = 'd4e5f6a7-b8c9-4d0e-1f2a-3b4c5d6e7f80'
  V4_POOL_ID = '6f7a8b9c-0d1e-4f2a-b3c4-d5e6f7a8b9c0'
  POOL_ID = 'a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d'
  HOST_A_ID = 'b2c3d4e5-f6a7-4b8c-9d0e-1f2a3b4c5d6e'
  HOST_B_ID = 'c3d4e5f6-a7b8-4c9d-8e0f-2a3b4c5d6e7f'
  TEMPLATE_ADAPTER_ID = 'd4e5f6a7-b8c9-4d0e-9f1a-3b4c5d6e7f80'
  TPL_ID = 'e5f6a7b8-c9d0-4e1f-8a2b-4c5d6e7f8a90'
  GOP_ID = 'f6a7b8c9-d0e1-4f2a-9b3c-5d6e7f8a9b01'

  def setup
    require_pwsh!(PWSH)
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

  # ---- the sentinel quoting (the subexpression class) ------------------------

  # A hostile id rides the miss sentinel as ONE single-quoted literal — the
  # message is composed in Ruby and PsQuote-quoted whole, so the shell never
  # evaluates it. On a double-quoted message the payload WOULD run (the
  # envelope's catch would answer FOG_SCVMM_ERROR instead), so the NotFound
  # assertion below is the mutation gate: revert the quoting and it reddens.
  def test_a_hostile_id_never_rides_a_subexpression_into_the_shell
    ['$(throw "pwned")', '"; throw "pwned"; "'].each do |payload|
      script = compose_script { @client.get_scvmm_vm(id: payload) }
      out = execute(script, 'Get-SCVirtualMachine' => [])

      error = assert_raises(Fog::Errors::NotFound) { answer(out) }
      assert_includes error.message, payload, 'the payload rides the message as text, never as code'

      # The job read's id is a GUID on the wire: the hostile payload is
      # refused in Ruby before any shell composes — it rides
      # nowhere, not even to the binder.
      error = assert_raises(Fog::Errors::NotFound) { @client.get_scvmm_job(id: payload) }
      assert_includes error.message, payload
    end
  end

  # ---- the duplicate-name guard (the zero-mutation class) ---------------------

  # The guard reads the name BEFORE the children and the create compose into
  # the job: a collision refuses with the sentinel, and neither the child nor
  # the create ever runs — the wrong-machine bind class dies here.
  def test_a_duplicate_name_refuses_before_any_child_or_create_runs
    script = compose_script do
      @client.new_scvmm_vm(name: 'vm-1', vm_host: 'host-a', path: 'C:\\VMs\\vm-1',
                           network_adapters: [{ vm_network: 'net-1' }])
    end
    out = execute(script, 'Get-SCVirtualMachine' => [vm_row],
                          'Get-SCVMNetwork' => [{ 'Id' => 'net-1', 'Name' => 'net-1' }])

    error = assert_raises(Fog::Hyperv::Errors::OperationRefused) { answer(out) }
    assert_includes error.message, 'vm-1'
    assert_empty calls_for('New-SCVirtualMachine'), 'the guard stops before the create'
    assert_empty calls_for('New-SCVirtualNetworkAdapter'), 'the guard stops before every child (zero mutations)'
  end

  def test_each_adapter_of_a_create_gets_the_network_it_named
    networks = %w[net-a net-b net-a]
    script = compose_script do
      @client.new_scvmm_vm(name: 'vm-1', vm_host: 'host-a', path: 'C:\\VMs\\vm-1',
                           network_adapters: networks.map { |network| { vm_network: network } })
    end
    execute(script, 'Get-SCVirtualMachine' => [],
                    'Get-SCVMNetwork' => [{ 'Id' => 'net-a', 'Name' => 'net-a' },
                                          { 'Id' => 'net-b', 'Name' => 'net-b' }])

    asked = calls_for('New-SCVirtualNetworkAdapter').map { |call| call[/\bVMNetwork=(\S+)/, 1] }

    assert_equal networks, asked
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
      # The duplicate-name guard reads this list before the create: an empty
      # answer lets the rating tests reach the pre-step.
      'Get-SCVirtualMachine' => []
    }
  end

  # ---- the D6 static-MAC picker (the taken-set class) -------------------------

  # The picker executes under pwsh here: the range arithmetic, the taken-set
  # normalization (hyphen, colon, bare-hex grant rows and a live adapter), the
  # two-NIC non-collision, and the determinism all run for real — the unit
  # string gates only prove the fragments SHIP.
  def test_two_pool_nics_pick_distinct_macs_and_avoid_every_taken_form
    script = compose_script do
      @client.new_scvmm_vm(name: 'vm-1', vm_host: 'host-a', path: 'C:\\VMs\\vm-1',
                           network_adapters: [{ mac_address_pool: 'pool-1' }, { mac_address_pool: 'pool-1' }],
                           avoid_macs: ['00-15-5D-00-00-01'])
    end
    fixtures = {
      'Get-SCVirtualMachine' => [],
      'Get-SCMACAddressPool' => [{ 'Id' => 'pool-id-1', 'Name' => 'pool-1',
                                   'MACAddressRangeStart' => '00:15:5D:00:00:00',
                                   'MACAddressRangeEnd' => '00:15:5D:00:00:FF' }],
      # The taken set must swallow every separator form: a hyphenated grant
      # row, a bare-hex grant row, and a colon-form live adapter.
      'Get-SCMACAddress' => [{ 'Address' => '00-15-5D-00-00-05' }, { 'MACAddress' => '00155D000006' }],
      'Get-SCVirtualNetworkAdapter' => [{ 'MACAddress' => '00:15:5D:00:00:07' }]
    }
    chosen = answer(execute(script, fixtures))[:chosen_macs]
    macs = chosen.map { |row| row[:mac_address] }

    assert_equal [0, 1], chosen.map { |row| row[:index] }, 'each pick reports its NIC index'
    assert_equal macs.uniq.size, macs.size, 'the second NIC never collides with the first'
    assert_equal %w[pool-id-1 pool-id-1], chosen.map { |row| row[:mac_address_pool_id] }
    macs.each do |mac|
      assert (PICK_RANGE_START..PICK_RANGE_END).cover?(mac.delete(':').to_i(16)),
             "the pick #{mac} rides inside the pool range"
      refute_includes %w[00:15:5d:00:00:01 00:15:5d:00:00:05 00:15:5d:00:00:06 00:15:5d:00:00:07], mac,
                      'every taken form stays taken'
    end
    assert_equal macs, answer(execute(script, fixtures))[:chosen_macs].map { |row| row[:mac_address] },
                 'the same name and range pick the same addresses again'
  end

  def test_an_exhausted_pool_refuses_before_any_child_or_create_runs
    script = compose_script do
      @client.new_scvmm_vm(name: 'vm-1', vm_host: 'host-a', path: 'C:\\VMs\\vm-1',
                           network_adapters: [{ mac_address_pool: 'pool-1' }],
                           avoid_macs: ['00:15:5D:00:00:00', '00:15:5D:00:00:01', '00:15:5D:00:00:02'])
    end
    fixtures = {
      'Get-SCVirtualMachine' => [],
      'Get-SCMACAddressPool' => [{ 'Id' => 'pool-id-1', 'Name' => 'pool-1',
                                   'MACAddressRangeStart' => '00:15:5D:00:00:00',
                                   'MACAddressRangeEnd' => '00:15:5D:00:00:02' }],
      'Get-SCMACAddress' => [],
      'Get-SCVirtualNetworkAdapter' => []
    }
    out = execute(script, fixtures)

    error = assert_raises(Fog::Hyperv::Errors::OperationRefused) { answer(out) }
    assert_includes error.message, 'exhausted'
    assert_empty calls_for('New-SCVirtualNetworkAdapter'), 'the refusal precedes every child'
    assert_empty calls_for('New-SCVirtualMachine'), 'the refusal precedes the create'
  end

  def test_an_explicit_mac_rides_static_and_reports_immediately
    script = compose_script do
      @client.new_scvmm_vm(name: 'vm-1', vm_host: 'host-a', path: 'C:\\VMs\\vm-1',
                           network_adapters: [{ mac_address: '00-15-5D-01-02-03' }])
    end
    reply = answer(execute(script, 'Get-SCVirtualMachine' => []))
    adapter = calls_for('New-SCVirtualNetworkAdapter').first

    assert_match(/MACAddress=00:15:5d:01:02:03/, adapter, 'the child carries the normalized address')
    assert_match(/MACAddressType=Static/, adapter)
    # One chosen MAC serializes as a bare row (the single-object JSON shape);
    # the client's wrap pass is what makes it a list — the raw decode answers
    # the bare row and the wrap turns it into the one-element list.
    assert_equal [{ index: 0, mac_address: '00:15:5d:01:02:03', mac_address_pool_id: nil }],
                 Fog::Hyperv.wrap_rows(reply[:chosen_macs])
  end

  def test_the_create_answers_the_precreate_template_adapter_ids
    script = compose_script do
      @client.new_scvmm_vm(name: 'vm-1', vm_template: 'template-1', vm_host: 'host-a',
                           path: 'C:\\VMs\\vm-1')
    end
    fixtures = {
      'Get-SCVMTemplate' => [{ 'Id' => TPL_ID, 'Name' => 'template-1' }],
      'Get-SCVirtualNetworkAdapter' => [{ 'Id' => TEMPLATE_ADAPTER_ID }],
      'Get-SCVirtualMachine' => []
    }

    reply = answer(execute(script, fixtures))

    assert_equal [TEMPLATE_ADAPTER_ID], Fog::Hyperv.wrap_rows(reply[:existing_adapter_ids])
    assert_match(/VMTemplate=#{TPL_ID}/, calls_for('Get-SCVirtualNetworkAdapter').first)
  end

  # ---- the create-time VLAN -----------------------------------------------------

  def test_a_vlan_rides_enabled_and_the_id_on_the_child
    script = compose_script do
      @client.new_scvmm_vm(name: 'vm-1', vm_host: 'host-a', path: 'C:\\VMs\\vm-1',
                           network_adapters: [{ vlan_id: 5 }])
    end
    answer(execute(script, 'Get-SCVirtualMachine' => []))
    adapter = calls_for('New-SCVirtualNetworkAdapter').first

    assert_match(/VLanEnabled=True/, adapter)
    assert_match(/VLanID=5/, adapter)
    refute_match(/MACAddress/, adapter, 'a MAC-less NIC composes no MAC parameter')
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
      'Get-SCVirtualMachine' => []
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

  # ---- the adapter field projection (the {} vs null class) -------------------

  # PS 5.1 serializes an if-without-else computed property that took no branch
  # as {} — an empty object where the contract promises null. The unbound refs
  # must answer null on the wire; the address lists answer null here and the
  # Ruby pass wraps them (unit-pinned); the enum fields answer their JSON forms.
  def test_the_adapter_fields_answer_null_not_empty_objects_for_unbound_refs
    script = compose_script do
      @client.set_scvmm_vm_network_adapter(id: SCVMM_ID, network_adapter_id: ADAPTER_ID,
                                           vm_network: 'net-1')
    end
    out = execute(script, 'Get-SCVirtualMachine' => [vm_row],
                          'Get-SCVirtualNetworkAdapter' => [{ 'Id' => ADAPTER_ID, 'VMId' => VM_ID,
                                                              'Name' => 'nic-1',
                                                              'VMNetwork' => nil, 'VMSubnet' => nil,
                                                              'LogicalSwitch' => nil, 'PortClassification' => nil,
                                                              'MACAddress' => '00:1D:2D:3E:4F:50',
                                                              'MACAddressType' => nil, 'MACAddressPoolId' => nil,
                                                              'IPV4AddressPoolId' => nil, 'IPv4Addresses' => nil,
                                                              'IPV6AddressPoolId' => nil, 'IPv6Addresses' => nil,
                                                              'VLanEnabled' => false, 'VLanID' => 0,
                                                              'IsConnected' => true }],
                          'Get-SCVMNetwork' => [{ 'Id' => '9e8d7c6b-5a49-4837-2c1b-0a9f8e7d6c5b',
                                                  'Name' => 'net-1' }])
    row = answer(out)[:network_adapter]

    assert_nil row[:vm_network_id], 'the unbound reference answers null, not {}'
    assert_nil row[:vm_subnet_id]
    assert_nil row[:logical_switch_id]
    assert_nil row[:port_classification_id]
    assert_nil row[:ipv4_addresses], 'the wire answers null; the Ruby pass wraps it to []'
    assert_nil row[:ipv6_addresses]
    # rubocop:disable-next Minitest/RefuteFalse -- the pin is the EXACT false: nil is another answer
    assert_equal false, row[:vlan_enabled]
    assert_equal 0, row[:vlan_id]
    assert_equal '', row[:mac_address_type], 'the [string] cast of nothing is the empty string'
  end

  # ---- the batch reads (the fan-out source class) ----------------------------

  # The shared power-status fan-out source: ONE scan answers every machine —
  # 50 hosts never pay 50 reads. The unplaced machine's null VMId rides as
  # null, never an empty string that would match nothing by luck.
  def test_the_states_read_answers_every_machine_in_one_scan
    script = compose_script { @client.get_scvmm_vm_states }
    out = execute(script, 'Get-SCVirtualMachine' => [
                    { 'VMId' => VM_ID, 'ID' => SCVMM_ID, 'Status' => 'Off' },
                    { 'VMId' => nil, 'ID' => SCVMM_ID, 'Status' => 'UnderCreation' }
                  ])
    rows = answer(out)[:states]

    assert_equal 2, rows.size, 'one scan, every machine'
    assert_equal 'Off', rows.first[:state]
    assert_equal SCVMM_ID, rows.first[:scvmm_id]
    assert_nil rows.last[:id], 'the unplaced machine answers a null VMId'
  end

  # The batch adapter MAC read: every machine's NIC addresses in ONE shell,
  # each row naming the machine by both identity shapes.
  def test_the_adapter_mac_read_answers_every_machine_in_one_shell
    script = compose_script { @client.get_scvmm_vm_network_adapters }
    out = execute(script, 'Get-SCVirtualMachine' => [
                    { 'VMId' => VM_ID, 'ID' => SCVMM_ID,
                      'VirtualNetworkAdapters' => [{ 'MACAddress' => '00-15-5D-B4-DC-01' }] },
                    { 'VMId' => nil, 'ID' => SCVMM_ID,
                      'VirtualNetworkAdapters' => [{ 'MACAddress' => '00-15-5D-B4-DC-02' }] }
                  ])
    rows = answer(out)[:network_adapters]

    assert_equal 2, rows.size
    assert_equal VM_ID, rows.first[:vm_id]
    assert_equal SCVMM_ID, rows.first[:scvmm_id]
    assert_equal '00-15-5D-B4-DC-01', rows.first[:mac_address]
    assert_nil rows.last[:vm_id], 'the unplaced machine answers a null VMId'
  end

  # The job read's error details: the measured ErrorInfo shape first, the flat
  # fallbacks second — a field that is absent or throws answers null, never a
  # crash.
  def test_the_job_read_answers_the_measured_error_details
    script = compose_script { @client.get_scvmm_job(id: SCVMM_ID) }
    out = execute(script, 'Get-SCJob' => [{
                    'Id' => SCVMM_ID, 'Name' => 'Create vm-1', 'Status' => 'Failed', 'Progress' => 45,
                    'ErrorInfo' => { 'Code' => 'FailedToAcquireLock', 'Problem' => 'the lock could not be acquired',
                                     'RecommendedAction' => 'retry the operation' }
                  }])
    job = answer(out)[:job]

    assert_equal 'Failed', job[:status]
    assert_equal '45', job[:progress]
    assert_equal 'FailedToAcquireLock', job[:error_code]
    assert_equal 'the lock could not be acquired', job[:error_message]
    assert_equal 'retry the operation', job[:recommended_action]
  end

  def test_the_job_read_falls_back_to_the_flat_error_fields
    script = compose_script { @client.get_scvmm_job(id: SCVMM_ID) }
    out = execute(script, 'Get-SCJob' => [{ 'Id' => SCVMM_ID, 'Status' => 'Failed',
                                            'ErrorCodeString' => 'Locked',
                                            'CSMMessageString' => 'locked out' }])
    job = answer(out)[:job]

    assert_equal 'Locked', job[:error_code]
    assert_equal 'locked out', job[:error_message]
    assert_nil job[:recommended_action]
  end

  # ---- the write-leg captures (the no-second-scan class) ---------------------

  def test_the_edit_capture_answers_the_written_row_without_a_second_scan
    script = compose_script { @client.set_scvmm_vm(id: SCVMM_ID, memory: 8192) }
    out = execute(script, 'Get-SCVirtualMachine' => [vm_row],
                          'Set-SCVirtualMachine' => [vm_row('Name' => 'vm-1')])
    row = answer(out)[:vm]

    assert_equal 'vm-1', row[:name], 'the written row IS the answer'
    assert_equal 1, calls_for('Get-SCVirtualMachine').size, 'the capture rides; no second scan'
  end

  def test_the_edit_falls_back_to_the_scan_when_the_write_answers_nothing
    script = compose_script { @client.set_scvmm_vm(id: SCVMM_ID, memory: 8192) }
    out = execute(script, 'Get-SCVirtualMachine' => [vm_row])
    answer(out)

    assert_equal 2, calls_for('Get-SCVirtualMachine').size, 'the null capture falls back to the scan'
    assert_equal 1, calls_for('Set-SCVirtualMachine').size, 'the write still rode'
  end

  def test_the_refresh_capture_answers_the_read_row_without_a_second_scan
    script = compose_script { @client.refresh_scvmm_vm(id: SCVMM_ID) }
    out = execute(script, 'Get-SCVirtualMachine' => [vm_row],
                          'Read-SCVirtualMachine' => [vm_row('Name' => 'renamed')])
    row = answer(out)[:vm]

    assert_equal 'renamed', row[:name], 'the read answer IS the row'
    assert_equal 1, calls_for('Read-SCVirtualMachine').size
    assert_equal 1, calls_for('Get-SCVirtualMachine').size, 'the capture rides; no second scan'
  end

  def test_the_refresh_falls_back_to_the_scan_when_the_read_answers_nothing
    script = compose_script { @client.refresh_scvmm_vm(id: SCVMM_ID) }
    out = execute(script, 'Get-SCVirtualMachine' => [vm_row])
    answer(out)

    assert_equal 2, calls_for('Get-SCVirtualMachine').size, 'the null capture falls back to the scan'
  end

  def test_the_adapter_set_capture_answers_the_written_adapter_without_a_re_resolve
    script = compose_script do
      @client.set_scvmm_vm_network_adapter(id: SCVMM_ID, network_adapter_id: ADAPTER_ID,
                                           vm_network: 'net-1')
    end
    out = execute(script, 'Get-SCVirtualMachine' => [vm_row],
                          'Get-SCVirtualNetworkAdapter' => [{ 'Id' => ADAPTER_ID, 'VMId' => VM_ID,
                                                              'Name' => 'nic-1' }],
                          'Get-SCVMNetwork' => [{ 'Id' => '9e8d7c6b-5a49-4837-2c1b-0a9f8e7d6c5b',
                                                  'Name' => 'net-1' }],
                          'Set-SCVirtualNetworkAdapter' => [{ 'Id' => ADAPTER_ID, 'VMId' => VM_ID,
                                                              'Name' => 'nic-1',
                                                              'MACAddress' => '00-15-5D-B4-DC-01' }])
    row = answer(out)[:network_adapter]

    assert_equal '00-15-5D-B4-DC-01', row[:mac_address], 'the captured row IS the answer'
    assert_equal 1, calls_for('Get-SCVirtualNetworkAdapter').size,
                 'the capture rides; no second adapter resolve'
  end

  def test_the_adapter_set_fallback_answers_the_reread_row
    script = compose_script do
      @client.set_scvmm_vm_network_adapter(id: SCVMM_ID, network_adapter_id: ADAPTER_ID,
                                           vm_network: 'net-1')
    end
    script = <<~PS + script
      $script:FogAdapterReads = 0
      function Get-SCVirtualNetworkAdapter {
        [CmdletBinding()] param($VM, $VMMServer, [switch]$All)
        Fog-StubRecord 'Get-SCVirtualNetworkAdapter' $PSBoundParameters
        $script:FogAdapterReads++
        if ($script:FogAdapterReads -gt 1) {
          [PSCustomObject]@{ Id = '#{ADAPTER_ID}'; VMId = '#{VM_ID}'; Name = 'nic-1';
                             MACAddress = '00-15-5D-B4-DC-01' }
        } else {
          Fog-StubRows 'Get-SCVirtualNetworkAdapter'
        }
      }
    PS
    out = execute(script, 'Get-SCVirtualMachine' => [vm_row],
                          'Get-SCVirtualNetworkAdapter' => [{ 'Id' => ADAPTER_ID, 'VMId' => VM_ID,
                                                              'Name' => 'nic-1',
                                                              'MACAddress' => '00-1D-2D-3E-4F-50' }],
                          'Get-SCVMNetwork' => [{ 'Id' => '9e8d7c6b-5a49-4837-2c1b-0a9f8e7d6c5b',
                                                  'Name' => 'net-1' }])
    row = answer(out)[:network_adapter]

    assert_equal '00-15-5D-B4-DC-01', row[:mac_address], 'the fallback row IS the answer'
    assert_equal 2, calls_for('Get-SCVirtualNetworkAdapter').size, 'the null capture re-resolves once'
    assert_equal 1, calls_for('Set-SCVirtualNetworkAdapter').size, 'the write still rode once'
  end

  def test_the_adapter_set_reports_not_found_when_capture_and_reread_are_null
    script = compose_script do
      @client.set_scvmm_vm_network_adapter(id: SCVMM_ID, network_adapter_id: ADAPTER_ID,
                                           vm_network: 'net-1')
    end
    script = <<~PS + script
      $script:FogAdapterReads = 0
      function Get-SCVirtualNetworkAdapter {
        [CmdletBinding()] param($VM, $VMMServer, [switch]$All)
        Fog-StubRecord 'Get-SCVirtualNetworkAdapter' $PSBoundParameters
        $script:FogAdapterReads++
        if ($script:FogAdapterReads -eq 1) { Fog-StubRows 'Get-SCVirtualNetworkAdapter' }
      }
    PS
    out = execute(script, 'Get-SCVirtualMachine' => [vm_row],
                          'Get-SCVirtualNetworkAdapter' => [{ 'Id' => ADAPTER_ID, 'VMId' => VM_ID,
                                                              'Name' => 'nic-1' }],
                          'Get-SCVMNetwork' => [{ 'Id' => '9e8d7c6b-5a49-4837-2c1b-0a9f8e7d6c5b',
                                                  'Name' => 'net-1' }])
    error = assert_raises(Fog::Errors::NotFound) { answer(out) }

    assert_includes error.message, ADAPTER_ID
    assert_equal 2, calls_for('Get-SCVirtualNetworkAdapter').size
    assert_equal 1, calls_for('Set-SCVirtualNetworkAdapter').size
  end

  def test_the_individual_adapter_add_answers_the_created_row
    script = compose_script { @client.add_scvmm_vm_network_adapter(id: SCVMM_ID) }
    out = execute(script, 'Get-SCVirtualMachine' => [vm_row])
    row = answer(out)[:network_adapter]

    assert_equal ADAPTER_ID, row[:id]
    assert_equal 'nic-1', row[:name]
    assert_equal '00155D0A0B0C', row[:mac_address]
    assert_equal 1, calls_for('New-SCVirtualNetworkAdapter').size
  end

  # ---- the finisher: the fixed steps, the gates, the ledger ------------------

  def finish_adapter(type, mac, overrides = {})
    {
      'Id' => ADAPTER_ID, 'VMId' => VM_ID, 'Name' => 'nic-1',
      'MACAddress' => mac, 'MACAddressType' => type,
      'VLanEnabled' => true, 'VLanID' => 100,
      'IPv4Addresses' => ['192.0.2.10'], 'IPv6Addresses' => []
    }.merge(overrides)
  end

  # Every clean finisher fixture answers a machine whose adapters already
  # carry the settled state — the stubs answer the fixture rows, so a
  # completed run needs the re-read to vouch for itself.
  def test_the_finisher_settles_verifies_and_starts_a_clean_machine
    script = compose_script do
      @client.finish_scvmm_vm(
        id: SCVMM_ID, cloud: 'lab-cloud', start: true,
        network_adapters: [{ mac_address: '00:15:5D:0A:0B:0C', vlan_id: 100,
                             ipv4_address_pool: 'v4-pool', ip_address: '192.0.2.10' }]
      )
    end
    out = execute(script,
                  'Get-SCVirtualMachine' => [vm_row('CloudId' => CLOUD_ID)],
                  'Get-SCVirtualNetworkAdapter' => [finish_adapter('Static', '00-15-5D-0A-0B-0C')],
                  'Get-SCCloud' => [{ 'Id' => CLOUD_ID, 'Name' => 'lab-cloud' }],
                  'Get-SCStaticIPAddressPool' => [{ 'Id' => V4_POOL_ID, 'Name' => 'v4-pool' }])
    reply = answer(out)

    assert reply[:completed]
    assert_equal VM_ID, reply[:vm][:vm_id]
    assert_equal 'Static', reply[:network_adapters].first[:mac_address_type]
    steps = reply[:steps].map { |step| [step[:name], step[:result]] }

    assert_includes steps, %w[pair_adapters done]
    assert_includes steps, %w[set_vlans done]
    assert_includes steps, %w[assign_cloud skipped], 'the cloud already matches'
    assert_includes steps, %w[verify_machine done]
    assert_includes steps, %w[start_machine done]
    assert_empty calls_for('Set-SCVirtualNetworkAdapter'), 'nothing differs — nothing is written'
    assert_empty calls_for('Set-SCVirtualMachine')
    assert_empty calls_for('Grant-SCIPAddress'), 'the family already holds the address'
    assert_equal 1, calls_for('Start-SCVirtualMachine').size
  end

  # The stubs answer the pre-mutation rows, so a machine that NEEDS a write
  # fails verification honestly — the run halts before the start and the
  # ledger names the failed step.
  def test_the_finisher_sets_a_dynamic_mac_and_halts_at_verification
    script = compose_script do
      @client.finish_scvmm_vm(id: SCVMM_ID, start: true,
                              network_adapters: [{ mac_address: '00:15:5d:0a:0b:0c' }])
    end
    out = execute(script,
                  'Get-SCVirtualMachine' => [vm_row],
                  'Get-SCVirtualNetworkAdapter' => [finish_adapter('Dynamic', '00-15-5D-0A-0B-0C')])
    reply = answer(out)

    refute reply[:completed]
    assert_empty calls_for('Start-SCVirtualMachine'), 'a failed step halts before the start'
    set_calls = calls_for('Set-SCVirtualNetworkAdapter')

    assert_equal 1, set_calls.size
    assert_match(/MACAddressType=Static/, set_calls.first)
    steps = reply[:steps]

    assert_equal 'done', steps.find { |step| step[:name] == 'pair_adapters' }[:result]
    assert_equal 'failed', steps.find { |step| step[:name] == 'verify_machine' }[:result]
    assert_match(/not Static|left Dynamic/, steps.find { |step| step[:name] == 'verify_machine' }[:message])
    refute(steps.any? { |step| step[:name] == 'start_machine' }, 'the halted steps never run')
  end

  def test_the_finisher_fails_pairing_when_no_adapter_carries_the_mac
    script = compose_script do
      @client.finish_scvmm_vm(id: SCVMM_ID, network_adapters: [{ mac_address: '00:15:5d:ff:ff:ff' }])
    end
    out = execute(script,
                  'Get-SCVirtualMachine' => [vm_row],
                  'Get-SCVirtualNetworkAdapter' => [finish_adapter('Static', '00-15-5D-0A-0B-0C')])
    reply = answer(out)

    refute reply[:completed]
    pair = reply[:steps].first

    assert_equal 'pair_adapters', pair[:name]
    assert_equal 'failed', pair[:result]
    assert_match(/no live adapter carries the requested MAC/, pair[:message])
    assert_empty calls_for('Set-SCVirtualNetworkAdapter')
    assert_empty calls_for('Grant-SCMACAddress')
    assert_empty calls_for('Start-SCVirtualMachine')
    assert_equal VM_ID, reply[:vm][:vm_id], 'the answer still carries the machine'
  end

  # The D6 fallback: a row without a MAC pairs with the unclaimed remainder
  # by order (the template adapters filtered out), and the step-4 picker pins
  # the extra template adapter from the default pool's range.
  def test_the_finisher_pairs_a_macless_row_by_order_and_pins_the_template_adapter
    script = compose_script do
      @client.finish_scvmm_vm(
        id: SCVMM_ID, default_mac_pool: 'lab-pool', existing_adapter_ids: [TEMPLATE_ADAPTER_ID],
        network_adapters: [{ mac_address_pool: 'lab-pool' }]
      )
    end
    out = execute(script,
                  'Get-SCVirtualMachine' => [vm_row],
                  'Get-SCVirtualNetworkAdapter' => [
                    { 'Id' => TEMPLATE_ADAPTER_ID, 'VMId' => VM_ID, 'Name' => 'template-nic',
                      'MACAddress' => '00-15-5D-00-00-AA', 'MACAddressType' => 'Dynamic' },
                    { 'Id' => ADAPTER_ID, 'VMId' => VM_ID, 'Name' => 'nic-1',
                      'MACAddress' => '00-15-5D-00-00-BB', 'MACAddressType' => 'Dynamic' }
                  ],
                  'Get-SCMACAddressPool' => [{ 'Id' => POOL_ID, 'Name' => 'lab-pool',
                                               'MACAddressRangeStart' => '00:15:5D:00:01:00',
                                               'MACAddressRangeEnd' => '00:15:5D:00:01:FF' }],
                  'Get-SCMACAddress' => [])
    reply = answer(out)

    refute reply[:completed]
    steps = reply[:steps]

    assert_equal 'done', steps.find { |step| step[:name] == 'pair_adapters' }[:result]
    assert_equal 'done', steps.find { |step| step[:name] == 'pin_template_adapters' }[:result]
    assert_equal 'failed', steps.find { |step| step[:name] == 'verify_machine' }[:result],
                 'the stubs answer the pre-mutation rows — verification honestly fails'
    grant_calls = calls_for('Grant-SCMACAddress')

    assert_equal 2, grant_calls.size, 'the row grant + the pinned extra grant'
    assert_match(/VirtualNetworkAdapter=#{TEMPLATE_ADAPTER_ID}/, grant_calls.last)
    assert_match(/MACAddress=00:15:5d:00:01:[0-9a-f]{2}/, grant_calls.last,
                 'the pick rides the pool range')
  end

  # The adapters of a template sit before the requested one, and nobody names their ids.
  def finish_beside_a_template_adapter(row)
    script = compose_script do
      @client.finish_scvmm_vm(id: SCVMM_ID, default_mac_pool: 'lab-pool', avoid_macs: ['00:15:5d:00:01:05'],
                              network_adapters: [row])
    end
    answer(execute(script,
                   'Get-SCVirtualMachine' => [vm_row],
                   'Get-SCVirtualNetworkAdapter' => [
                     finish_adapter('Dynamic', '00-00-00-00-00-00', 'Id' => TEMPLATE_ADAPTER_ID, 'Name' => 'template-nic'),
                     finish_adapter('Static', '00-15-5D-0A-0B-0C')
                   ],
                   'Get-SCMACAddressPool' => [{ 'Id' => POOL_ID, 'Name' => 'lab-pool',
                                                'MACAddressRangeStart' => '00:15:5D:00:01:05',
                                                'MACAddressRangeEnd' => '00:15:5D:00:01:06' }],
                   'Get-SCMACAddress' => []))
  end

  def test_an_adapter_of_the_template_becomes_static_when_every_row_has_a_mac
    steps = finish_beside_a_template_adapter(mac_address: '00:15:5d:0a:0b:0c')[:steps].to_h { |step| step.values_at(:name, :result) }

    assert_equal 'done', steps['pair_adapters']
    assert_equal 'done', steps['pin_template_adapters']
    writes = calls_for('Set-SCVirtualNetworkAdapter')

    assert_equal 1, writes.size, 'the requested adapter is right already'
    assert_match(/MACAddress=00:15:5d:00:01:06/, writes.first, 'an address that Foreman knows is not taken')
    assert_match(/MACAddressType=Static/, writes.first)
    assert_match(/VirtualNetworkAdapter=#{TEMPLATE_ADAPTER_ID}/, calls_for('Grant-SCMACAddress').first)
  end

  def test_a_row_without_a_mac_is_not_guessed_among_more_adapters
    reply = finish_beside_a_template_adapter(vlan_id: 100)
    pair = reply[:steps].first

    refute reply[:completed]
    assert_equal %w[pair_adapters failed], pair.values_at(:name, :result)
    assert_match(/\(1\) do not match the unclaimed live adapters \(2\)/, pair[:message])
    assert_empty calls_for('Set-SCVirtualNetworkAdapter')
  end

  def test_the_finisher_never_picks_an_address_the_pool_already_granted
    script = compose_script do
      @client.finish_scvmm_vm(id: SCVMM_ID, default_mac_pool: 'lab-pool', existing_adapter_ids: [ADAPTER_ID])
    end
    out = execute(script,
                  'Get-SCVirtualMachine' => [vm_row],
                  'Get-SCVirtualNetworkAdapter' => [finish_adapter('Dynamic', '00-15-5D-00-00-AA')],
                  'Get-SCMACAddressPool' => [{ 'Id' => POOL_ID, 'Name' => 'lab-pool',
                                               'MACAddressRangeStart' => '00:15:5D:00:01:05',
                                               'MACAddressRangeEnd' => '00:15:5D:00:01:06' }],
                  'Get-SCMACAddress' => [{ 'Address' => '00:15:5D:00:01:05' }])
    answer(out)

    assert_match(/MACAddress=00:15:5d:00:01:06/, calls_for('Grant-SCMACAddress').first.to_s)
  end

  def test_the_finisher_skips_a_grant_the_pool_already_lists
    script = compose_script do
      @client.finish_scvmm_vm(id: SCVMM_ID,
                              network_adapters: [{ mac_address: '00:15:5d:0a:0b:0c', mac_address_pool: 'lab-pool' }])
    end
    out = execute(script,
                  'Get-SCVirtualMachine' => [vm_row],
                  'Get-SCVirtualNetworkAdapter' => [finish_adapter('Static', '00-15-5D-0A-0B-0C',
                                                                   'VLanEnabled' => nil, 'VLanID' => nil,
                                                                   'IPv4Addresses' => [], 'IPv6Addresses' => [])],
                  'Get-SCMACAddressPool' => [{ 'Id' => POOL_ID, 'Name' => 'lab-pool' }],
                  'Get-SCMACAddress' => [{ 'Address' => '00:15:5D:0A:0B:0C' }])
    reply = answer(out)

    assert reply[:completed]
    assert_empty calls_for('Grant-SCMACAddress'), 'the pool already lists the address — no re-grant'
    assert_operator calls_for('Get-SCMACAddress').size, :>, 0, 'the idempotency read rides'
  end

  # The IP grants: the empty family auto-allocates (no named address); the
  # family already holding the named address skips — no double allocation.
  def test_the_finisher_grants_the_missing_address_and_skips_the_held_family
    script = compose_script do
      @client.finish_scvmm_vm(
        id: SCVMM_ID,
        network_adapters: [
          { mac_address: '00:15:5d:0a:0b:0c', ipv4_address_pool: 'v4-pool' },
          { mac_address: '00:15:5d:0a:0b:0d', ipv4_address_pool: 'v4-pool', ip_address: '192.0.2.10' }
        ]
      )
    end
    out = execute(script,
                  'Get-SCVirtualMachine' => [vm_row],
                  'Get-SCVirtualNetworkAdapter' => [
                    finish_adapter('Static', '00-15-5D-0A-0B-0C', 'VLanEnabled' => nil, 'VLanID' => nil,
                                                                  'IPv4Addresses' => [], 'IPv6Addresses' => []),
                    finish_adapter('Static', '00-15-5D-0A-0B-0D', 'Id' => '3a4b5c6d-7e8f-4091-a2b3-c4d5e6f70820',
                                                                  'Name' => 'nic-2', 'IPv4Addresses' => ['192.0.2.10'],
                                                                  'IPv6Addresses' => [], 'VLanEnabled' => nil, 'VLanID' => nil)
                  ],
                  'Get-SCStaticIPAddressPool' => [{ 'Id' => V4_POOL_ID, 'Name' => 'v4-pool' }])
    answer(out)

    grants = calls_for('Grant-SCIPAddress')

    assert_equal 1, grants.size, 'the empty family auto-allocates; the held family skips'
    refute_match(/ IPAddress=/, grants.first, 'the auto-allocate grant names no address')
  end

  def test_the_finisher_assigns_a_differing_cloud
    script = compose_script do
      @client.finish_scvmm_vm(id: SCVMM_ID, cloud: 'lab-cloud',
                              network_adapters: [{ mac_address: '00:15:5d:0a:0b:0c' }])
    end
    out = execute(script,
                  'Get-SCVirtualMachine' => [vm_row],
                  'Get-SCVirtualNetworkAdapter' => [finish_adapter('Static', '00-15-5D-0A-0B-0C',
                                                                   'VLanEnabled' => nil, 'VLanID' => nil,
                                                                   'IPv4Addresses' => [], 'IPv6Addresses' => [])],
                  'Get-SCCloud' => [{ 'Id' => CLOUD_ID, 'Name' => 'lab-cloud' }])
    reply = answer(out)

    assert_equal 1, calls_for('Set-SCVirtualMachine').size
    assert_match(/Cloud=#{CLOUD_ID}/, calls_for('Set-SCVirtualMachine').first)
    assert_equal 'failed', reply[:steps].find { |step| step[:name] == 'verify_machine' }[:result],
                 'the stub re-reads the pre-assignment row — verification honestly fails'
  end

  # The post-create settings: the owners ride their resolved order (never a sort),
  # and the VM-off guard refuses the write while the machine is not Off.
  def test_the_finisher_applies_preferred_owners_in_order
    script = compose_script do
      @client.finish_scvmm_vm(id: SCVMM_ID,
                              preferred_owners: ['node-b.example.com', 'node-a.example.com'])
    end
    out = execute(script,
                  'Get-SCVirtualMachine' => [vm_row],
                  'Get-SCVirtualNetworkAdapter' => [],
                  'Get-SCVMHost' => [
                    { 'Id' => HOST_A_ID, 'Name' => 'node-a.example.com' },
                    { 'Id' => HOST_B_ID, 'Name' => 'node-b.example.com' }
                  ])
    answer(out)

    set_call = calls_for('Set-SCVirtualMachine').first

    assert_match(/ClusterPreferredOwner=#{HOST_B_ID},#{HOST_A_ID}/, set_call,
                 'the failover priority is the caller array verbatim')
  end

  def test_the_finisher_refuses_the_off_settings_while_running
    script = compose_script do
      @client.finish_scvmm_vm(id: SCVMM_ID, dynamic_memory_enabled: true,
                              network_adapters: [{ mac_address: '00:15:5d:0a:0b:0c' }])
    end
    out = execute(script,
                  'Get-SCVirtualMachine' => [vm_row('Status' => 'Running')],
                  'Get-SCVirtualNetworkAdapter' => [finish_adapter('Static', '00-15-5D-0A-0B-0C',
                                                                   'VLanEnabled' => nil, 'VLanID' => nil,
                                                                   'IPv4Addresses' => [], 'IPv6Addresses' => [])])
    reply = answer(out)

    refute reply[:completed]
    settings = reply[:steps].find { |step| step[:name] == 'post_create_settings' }

    assert_equal 'failed', settings[:result]
    assert_match(/require the machine Off/, settings[:message])
    assert_empty calls_for('Set-SCVirtualMachine')
  end

  def test_the_finisher_turns_dynamic_memory_off_without_its_bounds
    script = compose_script do
      @client.finish_scvmm_vm(id: SCVMM_ID, dynamic_memory_enabled: false,
                              memory_minimum: 1024, memory_maximum: 8192)
    end
    out = execute(script,
                  'Get-SCVirtualMachine' => [vm_row('DynamicMemoryEnabled' => true,
                                                    'DynamicMemoryMinimumMB' => 512,
                                                    'DynamicMemoryMaximumMB' => 4096)],
                  'Get-SCVirtualNetworkAdapter' => [])
    reply = answer(out)

    assert reply[:completed]
    set_call = calls_for('Set-SCVirtualMachine').first

    assert_match(/DynamicMemoryEnabled=False/, set_call)
    refute_match(/DynamicMemoryM(in|ax)imumMB/, set_call)
  end

  def test_the_finisher_needs_a_pool_to_pin_a_dynamic_extra
    script = compose_script { @client.finish_scvmm_vm(id: SCVMM_ID, existing_adapter_ids: [TEMPLATE_ADAPTER_ID]) }
    out = execute(script,
                  'Get-SCVirtualMachine' => [vm_row],
                  'Get-SCVirtualNetworkAdapter' => [
                    { 'Id' => TEMPLATE_ADAPTER_ID, 'VMId' => VM_ID, 'Name' => 'template-nic',
                      'MACAddress' => '00-15-5D-00-00-AA', 'MACAddressType' => 'Dynamic' }
                  ])
    reply = answer(out)

    pin = reply[:steps].find { |step| step[:name] == 'pin_template_adapters' }

    assert_equal 'failed', pin[:result]
    assert_match(/no MAC address pool/, pin[:message])
    assert_empty calls_for('Grant-SCMACAddress')
  end

  # ---- the edit verb: the owners, the off-settings, the TPM refusal ------------

  def test_the_edit_applies_the_n32_settings_and_keeps_the_owner_order
    script = compose_script do
      @client.set_scvmm_vm(id: SCVMM_ID, dynamic_memory_enabled: true, memory_maximum: 8192,
                           highly_available: false,
                           preferred_owners: ['node-b.example.com', 'node-a.example.com'])
    end
    out = execute(script,
                  'Get-SCVirtualMachine' => [vm_row],
                  'Get-SCVMHost' => [
                    { 'Id' => HOST_A_ID, 'Name' => 'node-a.example.com' },
                    { 'Id' => HOST_B_ID, 'Name' => 'node-b.example.com' }
                  ])
    answer(out)

    set_call = calls_for('Set-SCVirtualMachine').first

    assert_match(/ClusterPreferredOwner=#{HOST_B_ID},#{HOST_A_ID}/, set_call)
    assert_match(/DynamicMemoryEnabled=True/, set_call)
    assert_match(/DynamicMemoryMaximumMB=8192/, set_call)
    assert_match(/HighlyAvailable=False/, set_call)
  end

  def test_the_edit_refuses_the_off_settings_while_the_machine_runs
    script = compose_script { @client.set_scvmm_vm(id: SCVMM_ID, dynamic_memory_enabled: true) }
    out = execute(script, 'Get-SCVirtualMachine' => [vm_row('Status' => 'Running')])

    assert_raises(Fog::Hyperv::Errors::OperationRefused) { answer(out) }
    assert_empty calls_for('Set-SCVirtualMachine')
  end

  # The TPM projection: the guarded computed answers nil when the object does
  # not answer the property (SCVMM 2025), never a crash.
  def test_the_tpm_enabled_projection_degrades_to_nil_when_the_object_does_not_answer
    script = compose_script { @client.get_scvmm_vm(id: SCVMM_ID) }
    out = execute(script, 'Get-SCVirtualMachine' => [vm_row])
    reply = answer(out)

    assert_nil reply[:vm][:tpm_enabled]

    out = execute(script, 'Get-SCVirtualMachine' => [vm_row('TPMEnabled' => true)])
    reply = answer(out)

    assert reply[:vm][:tpm_enabled]
  end

  # ---- the TPM write verbs: enable, disable, the Gen-1 and older-server refusals ---------

  def test_the_create_rides_tpm_enabled_true
    script = compose_script do
      @client.new_scvmm_vm(name: 'vm-1', vm_host: 'host-a', path: 'C:\\VMs\\vm-1',
                           generation: 2, tpm_enabled: true)
    end
    out = execute(script, 'Get-SCVirtualMachine' => [])
    answer(out)

    assert_match(/TPMEnabled=True/, calls_for('New-SCVirtualMachine').first)
  end

  def test_a_blank_create_with_tpm_false_rides_no_tpm_parameter
    script = compose_script do
      @client.new_scvmm_vm(name: 'vm-1', vm_host: 'host-a', path: 'C:\\VMs\\vm-1', tpm_enabled: false)
    end
    out = execute(script, 'Get-SCVirtualMachine' => [])
    answer(out)

    refute_match(/TPMEnabled/, calls_for('New-SCVirtualMachine').first,
                 'a blank create cannot turn an inherited TPM off')
  end

  def test_a_gen_1_template_refuses_the_tpm_create_before_the_create_runs
    script = compose_script do
      @client.new_scvmm_vm(name: 'vm-1', vm_template: 'template-1', vm_host: 'host-a',
                           path: 'C:\\VMs\\vm-1', tpm_enabled: true)
    end
    out = execute(script,
                  'Get-SCVirtualMachine' => [],
                  'Get-SCVMTemplate' => [{ 'Id' => TPL_ID, 'Name' => 'template-1', 'Generation' => 1 }])

    error = assert_raises(Fog::Hyperv::Errors::OperationRefused) { answer(out) }
    assert_includes error.message, 'generation 2'
    assert_empty calls_for('New-SCVirtualMachine'), 'the Gen-1 template refuses before the create'
  end

  def test_a_gen_1_template_can_still_turn_the_inherited_tpm_off
    script = compose_script do
      @client.new_scvmm_vm(name: 'vm-1', vm_template: 'template-1', vm_host: 'host-a',
                           path: 'C:\\VMs\\vm-1', tpm_enabled: false)
    end
    out = execute(script,
                  'Get-SCVirtualMachine' => [],
                  'Get-SCVMTemplate' => [{ 'Id' => TPL_ID, 'Name' => 'template-1', 'Generation' => 1 }])
    answer(out)

    assert_match(/TPMEnabled=False/, calls_for('New-SCVirtualMachine').first,
                 'disabling needs no Gen-2 guard — a Gen 1 template has no TPM to inherit')
  end

  def test_the_edit_rides_tpm_enabled_true_and_false
    [true, false].each do |enabled|
      script = compose_script { @client.set_scvmm_vm(id: SCVMM_ID, tpm_enabled: enabled) }
      out = execute(script,
                    'Get-SCVirtualMachine' => [vm_row('Generation' => 2)],
                    'Set-SCVirtualMachine' => [vm_row('Generation' => 2)])
      answer(out)

      assert_match(/TPMEnabled=#{enabled}/i, calls_for('Set-SCVirtualMachine').first,
                   "tpm_enabled=#{enabled} rides the write")
    end
  end

  def test_a_gen_1_machine_refuses_the_tpm_edit_before_the_write
    script = compose_script { @client.set_scvmm_vm(id: SCVMM_ID, tpm_enabled: true) }
    out = execute(script, 'Get-SCVirtualMachine' => [vm_row('Generation' => 1)])

    error = assert_raises(Fog::Hyperv::Errors::OperationRefused) { answer(out) }
    assert_includes error.message, 'generation 2'
    assert_empty calls_for('Set-SCVirtualMachine')
  end

  def test_the_tpm_edit_refuses_while_the_machine_runs
    script = compose_script { @client.set_scvmm_vm(id: SCVMM_ID, tpm_enabled: true) }
    out = execute(script, 'Get-SCVirtualMachine' => [vm_row('Generation' => 2, 'Status' => 'Running')])

    assert_raises(Fog::Hyperv::Errors::OperationRefused) { answer(out) }
    assert_empty calls_for('Set-SCVirtualMachine')
  end

  def test_an_older_server_answers_the_tpm_guard_as_a_refusal
    script = compose_script { @client.set_scvmm_vm(id: SCVMM_ID, tpm_enabled: true) }
    # The stub without the TPMEnabled parameter stands in for an older module.
    script = <<~PS + script
      function Set-SCVirtualMachine {
        [CmdletBinding()]
        param($VM, $Name, $Description, $MemoryMB, $CPUCount, $Cloud, $SecureBootTemplate,
              $SecureBootEnabled, $DynamicMemoryEnabled, $DynamicMemoryMinimumMB, $DynamicMemoryMaximumMB,
              $HighlyAvailable, $ClusterPreferredOwner, $JobGroup)
        Fog-StubRecord 'Set-SCVirtualMachine' $PSBoundParameters
      }
    PS
    out = execute(script, 'Get-SCVirtualMachine' => [vm_row('Generation' => 2)])

    error = assert_raises(Fog::Hyperv::Errors::OperationRefused) { answer(out) }
    assert_includes error.message, 'not supported'
    assert_empty calls_for('Set-SCVirtualMachine'), 'the guard refuses before the write'
  end

  def test_the_create_guard_on_an_older_server_answers_a_refusal
    script = compose_script do
      @client.new_scvmm_vm(name: 'vm-1', vm_host: 'host-a', path: 'C:\\VMs\\vm-1',
                           generation: 2, tpm_enabled: true)
    end
    script = <<~PS + script
      function New-SCVirtualMachine {
        [CmdletBinding()]
        param($Name, $VMTemplate, $VMHost, $Path, $VMMServer, $JobGroup,
              $HardwareProfile, $SecureBootTemplate, $SecureBootEnabled, $Description,
              $MemoryMB, $CPUCount, $Generation, [switch]$RunAsynchronously, $JobVariable,
              $GuestOSProfile, $ComputerName, $DynamicMemoryEnabled,
              $DynamicMemoryMinimumMB, $DynamicMemoryMaximumMB)
        Fog-StubRecord 'New-SCVirtualMachine' $PSBoundParameters
      }
    PS
    out = execute(script, 'Get-SCVirtualMachine' => [])

    error = assert_raises(Fog::Hyperv::Errors::OperationRefused) { answer(out) }
    assert_includes error.message, 'not supported'
    assert_empty calls_for('New-SCVirtualMachine')
  end

  def test_the_finisher_applies_tpm_inside_its_settings_step
    script = compose_script { @client.finish_scvmm_vm(id: SCVMM_ID, tpm_enabled: true) }
    out = execute(script,
                  'Get-SCVirtualMachine' => [vm_row('Generation' => 2, 'TPMEnabled' => false)],
                  'Get-SCVirtualNetworkAdapter' => [])
    reply = answer(out)

    assert reply[:completed], 'the TPM write rides the ledger, not a top-level abort'
    assert_match(/TPMEnabled=True/, calls_for('Set-SCVirtualMachine').first)
    settings = reply[:steps].find { |step| step[:name] == 'post_create_settings' }

    assert_equal 'done', settings[:result]
    assert_equal 'dynamic memory, HA, preferred owners, TPM', settings[:target]
  end

  def test_the_finisher_records_a_gen_1_tpm_failure_in_its_ledger
    script = compose_script { @client.finish_scvmm_vm(id: SCVMM_ID, tpm_enabled: true) }
    out = execute(script,
                  'Get-SCVirtualMachine' => [vm_row('Generation' => 1, 'TPMEnabled' => false)],
                  'Get-SCVirtualNetworkAdapter' => [])
    reply = answer(out)

    refute reply[:completed]
    settings = reply[:steps].find { |step| step[:name] == 'post_create_settings' }

    assert_equal 'failed', settings[:result]
    assert_match(/generation 2/, settings[:message])
    assert_empty calls_for('Set-SCVirtualMachine'), 'the step refuses before the write'
  end

  # ---- the auto-placement: the blank path auto-selects -------------------------

  def placement_host(cluster:, free_bytes: 10_737_418_240)
    host = { 'Name' => 'node1.example.com', 'ComputerName' => 'node1',
             'VMPaths' => ['C:\\ClusterStorage\\Volume1\\VirtualMachines'],
             'DiskVolumes' => [{ 'Name' => 'C:\\', 'FreeSpace' => free_bytes }] }
    if cluster
      host['HostCluster'] = { 'SharedVolumes' => [{ 'Name' => 'C:\\ClusterStorage\\Volume1',
                                                    'FreeSpace' => free_bytes }] }
    end
    host
  end

  def test_the_blank_path_places_on_the_cluster_largest_free_csv
    script = compose_script { @client.new_scvmm_vm(name: 'vm', vm_host: 'node1.example.com', memory: 2048) }
    out = execute(script, 'Get-SCVirtualMachine' => [], 'Get-SCVMHost' => [placement_host(cluster: true)])
    reply = answer(out)

    assert_match(/Path=C:\\ClusterStorage\\Volume1/, calls_for('New-SCVirtualMachine').first)
    assert_equal 'C:\\ClusterStorage\\Volume1', reply[:placement_path]
  end

  def test_the_blank_path_falls_to_the_vmpath_backing_volume_when_standalone
    script = compose_script { @client.new_scvmm_vm(name: 'vm', vm_host: 'node1.example.com', memory: 2048) }
    out = execute(script,
                  'Get-SCVirtualMachine' => [],
                  'Get-SCVMHost' => [{
                    'Name' => 'node1.example.com', 'ComputerName' => 'node1',
                    'VMPaths' => ['D:\\VMs', 'E:\\VMs'],
                    'DiskVolumes' => [{ 'Name' => 'D:\\', 'FreeSpace' => 5_368_709_120 },
                                      { 'Name' => 'E:\\', 'FreeSpace' => 1_073_741_824 }]
                  }])
    reply = answer(out)

    assert_match(/Path=D:\\VMs/, calls_for('New-SCVirtualMachine').first)
    assert_equal 'D:\\VMs', reply[:placement_path]
  end

  def test_the_blank_path_refuses_when_no_volume_fits
    script = compose_script { @client.new_scvmm_vm(name: 'vm', vm_host: 'node1.example.com', memory: 2048) }
    out = execute(script,
                  'Get-SCVirtualMachine' => [],
                  'Get-SCVMHost' => [placement_host(cluster: true, free_bytes: 1_073_741_824)])

    error = assert_raises(Fog::Hyperv::Errors::OperationRefused) { answer(out) }
    assert_match(/needed 2147483648 bytes/, error.message)
    assert_empty calls_for('New-SCVirtualMachine'), 'the refusal costs the create'
  end

  # The rated branch: the placement rides the rating's VMHost object (the
  # probe-verified shape), not the rating row itself.
  def test_the_rated_branch_places_on_the_rating_hosts_volumes
    script = compose_script do
      @client.new_scvmm_vm(name: 'vm', cloud: 'lab-cloud', vm_template: 'lab-golden', memory: 2048)
    end
    out = execute(script,
                  'Get-SCVirtualMachine' => [],
                  'Get-SCCloud' => [{ 'Id' => CLOUD_ID, 'Name' => 'lab-cloud',
                                      'HostGroup' => [{ 'Id' => 'hg-1' }] }],
                  'Get-SCVMHost' => [{ 'Name' => 'node1.example.com', 'ComputerName' => 'node1',
                                       'Data' => { 'HostGroupID' => 'hg-1' } }],
                  'Get-SCVMTemplate' => [{ 'Id' => TPL_ID, 'Name' => 'lab-golden' }],
                  'Get-SCVMHostRating' => [{ 'Rating' => 100, 'Name' => 'node1.example.com',
                                             'VMHost' => placement_host(cluster: true) }])
    reply = answer(out)

    assert_match(/Path=C:\\ClusterStorage\\Volume1/, calls_for('New-SCVirtualMachine').first)
    assert_equal 'C:\\ClusterStorage\\Volume1', reply[:placement_path]
  end

  # A host group covers the groups below it, and not a group whose name only starts the same.
  def test_a_host_group_rates_the_hosts_of_its_nested_groups
    script = compose_script do
      @client.new_scvmm_vm(name: 'vm', host_group: 'hg-1', vm_template: 'lab-golden', memory: 2048)
    end
    hosts = { 'node1' => 'hg-1', 'node2' => 'hg-2', 'node3' => 'hg-3' }
    execute(script,
            'Get-SCVirtualMachine' => [],
            'Get-SCVMHostGroup' => [{ 'Id' => 'hg-1', 'Name' => 'Lab', 'Path' => 'All Hosts\\Lab' },
                                    { 'Id' => 'hg-2', 'Name' => 'Rack', 'Path' => 'All Hosts\\Lab\\Rack' },
                                    { 'Id' => 'hg-3', 'Name' => 'Lab2', 'Path' => 'All Hosts\\Lab2' }],
            'Get-SCVMHost' => hosts.map { |name, group| { 'Name' => name, 'Data' => { 'HostGroupID' => group } } },
            'Get-SCVMTemplate' => [{ 'Id' => TPL_ID, 'Name' => 'lab-golden' }],
            'Get-SCVMHostRating' => [])
    rating = calls_for('Get-SCVMHostRating').first

    assert_match(/node1/, rating)
    assert_match(/node2/, rating)
    refute_match(/node3/, rating)
  end

  # ---- the guest OS profile create: it resolves to its typed object ------------

  def test_the_template_create_resolves_the_guest_os_profile_and_computer_name
    script = compose_script do
      @client.new_scvmm_vm(name: 'img', vm_host: 'node1.example.com', path: 'C:\\VMs',
                           vm_template: 'lab-golden', guest_os_profile: 'win2022', computer_name: 'img-01')
    end
    out = execute(script,
                  'Get-SCVirtualMachine' => [],
                  'Get-SCVMTemplate' => [{ 'Id' => TPL_ID, 'Name' => 'lab-golden' }],
                  'Get-SCGuestOSProfile' => [{ 'Id' => GOP_ID, 'Name' => 'win2022' }])
    answer(out)

    assert_equal 1, calls_for('Get-SCGuestOSProfile').size
    create_call = calls_for('New-SCVirtualMachine').first

    assert_match(/GuestOSProfile=#{GOP_ID}/, create_call)
    assert_match(/ComputerName=img-01/, create_call)
  end

  # ---- the device edit -------------------------------------------------------

  OTHER_ADAPTER_ID = '1b2c3d4e-5f60-4718-8293-a4b5c6d7e8f9'
  DISK_ID = '5c6d7e8f-9a0b-41c2-d3e4-f5a6b7c8d9e0'
  OTHER_DISK_ID = '6d7e8f90-ab1c-42d3-84f5-a6b7c8d9e0f1'
  MUTATIONS = /\A(?:New|Set|Remove|Expand|Grant|Revoke)-SC/

  def device_fixtures(overrides = {})
    { 'Get-SCVirtualMachine' => [vm_row],
      'Get-SCVirtualNetworkAdapter' => [
        { 'Id' => ADAPTER_ID, 'Name' => 'nic-1', 'MACAddress' => '00:15:5D:0A:0B:0C', 'MACAddressType' => 'Static' },
        { 'Id' => OTHER_ADAPTER_ID, 'Name' => 'nic-2', 'MACAddress' => '00:15:5D:0A:0B:0D', 'MACAddressType' => 'Static' }
      ],
      'Get-SCVirtualDiskDrive' => [{ 'Id' => DISK_ID, 'VirtualHardDisk' => { 'Size' => 4_294_967_296 } }],
      'Get-SCVMNetwork' => [{ 'Id' => 'net-a', 'Name' => 'net-a' }, { 'Id' => 'net-b', 'Name' => 'net-b' }],
      'Get-SCMACAddressPool' => [{ 'Id' => POOL_ID, 'Name' => 'mac-pool' }] }.merge(overrides)
  end

  def edit_devices(fixtures = device_fixtures, **args)
    execute(compose_script { @client.edit_scvmm_vm_devices(id: SCVMM_ID, **args) }, fixtures)
  end

  def mutations
    calls.grep(MUTATIONS).map { |call| call[/\A\S+/] }
  end

  def test_the_device_edit_removes_then_changes_then_adds
    out = edit_devices(
      network_adapters: [{ action: 'add', vm_network: 'net-b' },
                         { action: 'set', network_adapter_id: ADAPTER_ID, vm_network: 'net-a', mac_address: '00155D0A0B0E' },
                         { action: 'remove', network_adapter_id: OTHER_ADAPTER_ID }],
      hard_drives: [{ action: 'add', bus: 0, lun: 1, file_name: 'data.vhdx', size: 1_073_741_824 },
                    { action: 'expand', hard_disk_drive_id: DISK_ID, size: 8_589_934_592 }]
    )
    reply = answer(out)

    assert reply[:completed]
    assert_equal %w[done] * 5, reply[:steps].map { |step| step[:result] }
    assert_equal %w[Remove-SCVirtualNetworkAdapter Set-SCVirtualNetworkAdapter New-SCVirtualNetworkAdapter
                    Expand-SCVirtualDiskDrive New-SCVirtualDiskDrive], mutations
    assert_match(/Adapter=#{OTHER_ADAPTER_ID}/, calls_for('Remove-SCVirtualNetworkAdapter').first)
    assert_match(/VMNetwork=net-a/, calls_for('Set-SCVirtualNetworkAdapter').first)
    assert_match(/VMNetwork=net-b/, calls_for('New-SCVirtualNetworkAdapter').first)
  end

  def test_a_device_edit_naming_a_missing_object_changes_nothing
    good = { action: 'remove', network_adapter_id: OTHER_ADAPTER_ID }
    [{ network_adapters: [good, { action: 'add', mac_address_pool: 'gone' }] },
     { network_adapters: [good, { action: 'set', network_adapter_id: 'gone', vlan_id: 7 }] },
     { network_adapters: [good], hard_drives: [{ action: 'remove', hard_disk_drive_id: 'gone' }] }].each do |args|
      error = assert_raises(Fog::Errors::NotFound) { answer(edit_devices(**args)) }

      assert_includes error.message, 'gone'
      assert_empty mutations
    end
  end

  def test_a_device_edit_never_shrinks_a_disk
    out = edit_devices(network_adapters: [{ action: 'remove', network_adapter_id: OTHER_ADAPTER_ID }],
                       hard_drives: [{ action: 'expand', hard_disk_drive_id: DISK_ID, size: 2_147_483_648 }])

    assert_raises(Fog::Hyperv::Errors::OperationRefused) { answer(out) }
    assert_empty mutations
  end

  def test_a_device_edit_checks_maximum_size_for_dynamic_vhdx_expand
    vhdx = { 'Size' => 4_194_304, 'MaximumSize' => 2_147_483_648 }
    fixtures = device_fixtures('Get-SCVirtualDiskDrive' => [{ 'Id' => DISK_ID, 'VirtualHardDisk' => vhdx }])
    out = edit_devices(fixtures, hard_drives: [{ action: 'expand', hard_disk_drive_id: DISK_ID, size: 2_147_483_648 }])

    assert_raises(Fog::Hyperv::Errors::OperationRefused) { answer(out) }
    assert_empty mutations
  end

  def test_a_failed_device_edit_dismisses_update_failed_state
    fixtures = device_fixtures('Get-SCVirtualMachine' => [vm_row('Status' => 'UpdateFailed')],
                               'FailIn' => ['Remove-SCVirtualDiskDrive'])
    out = edit_devices(fixtures, hard_drives: [{ action: 'remove', hard_disk_drive_id: DISK_ID }])

    refute answer(out)[:completed]
    assert_equal 1, calls_for('Repair-SCVirtualMachine').size
    assert_match(/Dismiss=True/, calls_for('Repair-SCVirtualMachine').first)
  end

  def test_a_failed_step_names_its_row_and_stops_the_rest
    blank = [{ 'Id' => ADAPTER_ID, 'Name' => 'nic-1', 'MACAddress' => nil, 'MACAddressType' => 'Dynamic' }]
    out = edit_devices(device_fixtures('Get-SCVirtualNetworkAdapter' => blank),
                       network_adapters: [{ action: 'set', network_adapter_id: ADAPTER_ID, mac_address_pool: 'mac-pool' }],
                       hard_drives: [{ action: 'remove', hard_disk_drive_id: DISK_ID }])
    reply = answer(out)

    refute reply[:completed]
    assert_equal [['grant_mac_address', "adapter #{ADAPTER_ID}", 'failed', 'the pool granted no MAC address']],
                 reply[:steps].map { |step| step.values_at(:name, :target, :result, :message) }
    assert_empty calls_for('Remove-SCVirtualDiskDrive')
  end

  def test_a_granted_mac_that_stays_dynamic_is_made_static
    dynamic = [{ 'Id' => ADAPTER_ID, 'Name' => 'nic-1', 'MACAddress' => '00:15:5D:0A:0B:0C', 'MACAddressType' => 'Dynamic' }]
    out = edit_devices(device_fixtures('Get-SCVirtualNetworkAdapter' => dynamic),
                       network_adapters: [{ action: 'add', vm_network: 'net-a', mac_address_pool: 'mac-pool' }])

    assert answer(out)[:completed]
    assert_match(/MACAddress=00:15:5D:0A:0B:0C MACAddressType=Static/, calls_for('Set-SCVirtualNetworkAdapter').first)
  end

  # Foreman stores these addresses, so each row that writes one must report it.
  def test_every_written_mac_is_reported
    reply = answer(edit_devices(
                     network_adapters: [{ action: 'set', network_adapter_id: OTHER_ADAPTER_ID, mac_address: '00155D0A0B0E' },
                                        { action: 'add', vm_network: 'net-a', mac_address: '00155D0A0B0F' },
                                        { action: 'add', vm_network: 'net-b', mac_address_pool: 'mac-pool' }]
                   ))

    assert_equal [['set', OTHER_ADAPTER_ID, '00:15:5d:0a:0b:0e', false], ['add', ADAPTER_ID, '00:15:5d:0a:0b:0f', false],
                  ['add', ADAPTER_ID, '00:15:5D:0A:0B:0C', true]],
                 reply[:network_adapters].map { |row| row.values_at(:action, :id, :mac_address, :from_pool) }
  end

  def test_a_row_that_writes_no_mac_reports_none
    reply = answer(edit_devices(network_adapters: [{ action: 'remove', network_adapter_id: OTHER_ADAPTER_ID },
                                                   { action: 'set', network_adapter_id: ADAPTER_ID, vm_network: 'net-a' }]))

    assert reply[:completed]
    assert_empty reply[:network_adapters]
  end

  def test_an_address_already_released_is_skipped_and_the_removal_still_runs
    out = edit_devices(device_fixtures('Get-SCIPAddress' => [{ 'Id' => 'ip-1', 'Address' => '192.0.2.5' }]),
                       network_adapters: [{ action: 'remove', network_adapter_id: ADAPTER_ID,
                                            revoke_ip_addresses: %w[192.0.2.5 192.0.2.6] }])
    reply = answer(out)

    assert_equal %w[done skipped done], reply[:steps].map { |step| step[:result] }
    assert_equal %w[Revoke-SCIPAddress Remove-SCVirtualNetworkAdapter], mutations
  end

  # ---- a failure at every step ------------------------------------------------

  # Runs clean first, then fails each changing cmdlet in turn. What ran before
  # the failure must be reported, and nothing may run after it.
  def assert_stops_at_every_change(expected, fixtures)
    yield fixtures

    assert_equal expected, mutations

    expected.uniq.each do |cmdlet|
      reply = answer(yield(fixtures.merge('FailIn' => [cmdlet])))
      last = reply[:steps].last

      refute reply[:completed], cmdlet
      assert_equal 'failed', last[:result], cmdlet
      assert_includes last[:message], "injected failure in #{cmdlet}"
      assert_equal expected[0..expected.index(cmdlet)], mutations
      assert_empty calls_for('Start-SCVirtualMachine')
    end
  end

  def test_a_device_edit_stops_at_whichever_change_fails
    fixtures = device_fixtures(
      'Get-SCVirtualDiskDrive' => [{ 'Id' => DISK_ID, 'VirtualHardDisk' => { 'Size' => 4_294_967_296 } },
                                   { 'Id' => OTHER_DISK_ID, 'VirtualHardDisk' => nil }],
      'Get-SCIPAddress' => [{ 'Id' => 'ip-1', 'Address' => '192.0.2.5' }],
      'Get-SCStaticIPAddressPool' => [{ 'Id' => V4_POOL_ID, 'Name' => 'v4-pool' }]
    )
    adapters = [{ action: 'remove', network_adapter_id: OTHER_ADAPTER_ID, revoke_ip_addresses: ['192.0.2.5'] },
                { action: 'set', network_adapter_id: ADAPTER_ID, vm_network: 'net-a' },
                { action: 'add', vm_network: 'net-b', mac_address_pool: 'mac-pool', ipv4_address_pool: 'v4-pool' }]
    disks = [{ action: 'remove', hard_disk_drive_id: OTHER_DISK_ID },
             { action: 'expand', hard_disk_drive_id: DISK_ID, size: 8_589_934_592 },
             { action: 'add', bus: 0, lun: 1, file_name: 'data.vhdx', size: 1_073_741_824 }]
    changes = %w[Revoke-SCIPAddress Remove-SCVirtualNetworkAdapter Set-SCVirtualNetworkAdapter
                 New-SCVirtualNetworkAdapter Grant-SCMACAddress Grant-SCIPAddress
                 Remove-SCVirtualDiskDrive Expand-SCVirtualDiskDrive New-SCVirtualDiskDrive]

    assert_stops_at_every_change(changes, fixtures) do |rows|
      edit_devices(rows, network_adapters: adapters, hard_drives: disks)
    end
  end

  def test_the_finisher_stops_at_whichever_change_fails
    adapter = finish_adapter('Dynamic', '00-15-5D-0A-0B-0C', 'VLanEnabled' => false, 'VLanID' => 0, 'IPv4Addresses' => [])
    fixtures = { 'Get-SCVirtualMachine' => [vm_row], 'Get-SCVirtualNetworkAdapter' => [adapter],
                 'Get-SCCloud' => [{ 'Id' => CLOUD_ID, 'Name' => 'lab-cloud' }],
                 'Get-SCMACAddressPool' => [{ 'Id' => POOL_ID, 'Name' => 'lab-pool' }],
                 'Get-SCStaticIPAddressPool' => [{ 'Id' => V4_POOL_ID, 'Name' => 'v4-pool' }] }
    row = { mac_address: '00:15:5d:0a:0b:0c', mac_address_pool: 'lab-pool', vlan_id: 7, ipv4_address_pool: 'v4-pool' }
    # The second Set- calls are the VLAN and the memory setting.
    changes = %w[Set-SCVirtualNetworkAdapter Grant-SCMACAddress Set-SCVirtualNetworkAdapter Grant-SCIPAddress
                 Set-SCVirtualMachine Set-SCVirtualMachine]

    assert_stops_at_every_change(changes, fixtures) do |rows|
      execute(compose_script do
        @client.finish_scvmm_vm(id: SCVMM_ID, cloud: 'lab-cloud', dynamic_memory_enabled: true, start: true,
                                network_adapters: [row])
      end, rows)
    end
  end

  def test_the_finisher_inherits_default_mac_pool_from_parent_host_group
    root_group = { 'Id' => '11111111-1111-1111-1111-111111111111', 'Name' => 'All Hosts', 'ParentHostGroup' => nil }
    child_group = { 'Id' => '22222222-2222-2222-2222-222222222222', 'Name' => 'Denver',
                    'ParentHostGroup' => root_group }
    adapter = finish_adapter('Static', '00-15-5D-0A-0B-0C')
    script = compose_script do
      @client.finish_scvmm_vm(id: SCVMM_ID, host_group: child_group['Id'],
                              network_adapters: [{ mac_address: '00:15:5d:0a:0b:0c' }])
    end
    reply = answer(execute(script,
                           'Get-SCVirtualMachine' => [vm_row],
                           'Get-SCVirtualNetworkAdapter' => [adapter],
                           'Get-SCVMHostGroup' => [root_group, child_group],
                           'Get-SCMACAddressPool' => [{ 'Id' => POOL_ID, 'Name' => 'All Hosts Pool',
                                                        'HostGroups' => [root_group] }],
                           'Get-SCMACAddress' => []))

    refute_equal 'FOG_SCVMM_NOT_FOUND', reply[:fog_error],
                 'a MAC pool assigned to All Hosts must serve child host groups via ParentHostGroup'
    assert_equal 'done', reply[:steps].find { |step| step[:name] == 'pair_adapters' }[:result]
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
