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
require 'fog/hyperv/compute/requests/revoke_scvmm_ip_address'
require 'fog/hyperv/compute/requests/grant_scvmm_mac_address'
require 'fog/hyperv/compute/requests/add_scvmm_vm_network_adapter'
require 'fog/hyperv/compute/requests/set_scvmm_vm_network_adapter'
require 'fog/hyperv/compute/requests/set_scvmm_vm'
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
      # refused in Ruby before any shell composes (B4.10(b)) — it rides
      # nowhere, not even to the binder.
      error = assert_raises(Fog::Errors::NotFound) { @client.get_scvmm_job(id: payload) }
      assert_includes error.message, payload

      script = compose_script do
        @client.revoke_scvmm_ip_address(id: payload, network_adapter_id: 'ad-1', ip_address: '192.0.2.10')
      end
      out = execute(script, 'Get-SCVirtualMachine' => [])

      error = assert_raises(Fog::Errors::NotFound) { answer(out) }
      assert_includes error.message, payload
      assert_empty calls_for('Revoke-SCIPAddress'), 'a miss stops before any mutation'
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

  # ---- the create-time VLAN (B4.3) ----------------------------------------------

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

  # ---- the named MAC grant ------------------------------------------------------

  def test_the_mac_grant_carries_the_named_address
    script = compose_script do
      @client.grant_scvmm_mac_address(id: SCVMM_ID, network_adapter_id: ADAPTER_ID,
                                      mac_address_pool: 'pool-1', mac_address: '00-15-5D-B4-DC-01')
    end
    out = execute(script, 'Get-SCVirtualMachine' => [vm_row],
                          'Get-SCVirtualNetworkAdapter' => [{ 'Id' => ADAPTER_ID, 'VMId' => VM_ID }],
                          'Get-SCMACAddressPool' => [{ 'Id' => 'pool-id-1', 'Name' => 'pool-1' }])
    answer(out)
    grant = calls_for('Grant-SCMACAddress').first

    assert_match(/MACAddress=00:15:5d:b4:dc:01/, grant, 'the named grant rides the canonical form')
    assert_match(/MACAddressPool=pool-id-1/, grant)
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
    out = execute(script, 'Get-SCVirtualNetworkAdapter' => [
                    { 'VMId' => VM_ID, 'VM' => { 'ID' => SCVMM_ID }, 'MACAddress' => '00-15-5D-B4-DC-01' },
                    { 'VMId' => nil, 'VM' => { 'ID' => SCVMM_ID }, 'MACAddress' => '00-15-5D-B4-DC-02' }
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
    answer(out)

    assert_equal 1, calls_for('Get-SCVirtualNetworkAdapter').size,
                 'the capture rides; no second adapter resolve'
  end

  # The profile section projects the OS name and nothing else — the
  # zero-secrets bound holds on the wire, not only in the projection list.
  def test_the_guest_os_profile_section_projects_the_os_name_and_nothing_else
    script = compose_script { @client.get_scvmm_fabric(sections: [:guest_os_profiles]) }
    out = execute(script, 'Get-SCGuestOSProfile' => [{
                    'Id' => 'bb9e3ba6-64af-5a17-bf9d-28b3fc974e7b', 'Name' => 'Windows Server 2022',
                    'OperatingSystem' => { 'Name' => 'Windows Server 2022' },
                    'Password' => 'a-secret-that-never-rides', 'ProductKey' => 'another-one'
                  }])
    rows = answer(out)[:guest_os_profiles]

    assert_equal 1, rows.size
    assert_equal 'Windows Server 2022', rows.first[:operating_system]
    assert_equal %i[id name operating_system], rows.first.keys.sort
    refute_match(/password|productkey/i, out, 'the secret fields never ride the wire')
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
