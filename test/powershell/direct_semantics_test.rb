# frozen_string_literal: true

require 'test_helper'
require 'json'
require 'tmpdir'
require 'fileutils'
require 'timeout'
require 'fog/hyperv/compute/models/bios'
require 'fog/hyperv/compute/models/firmware'
require 'fog/hyperv/compute/models/network_adapter'
require 'fog/hyperv/compute/models/network_adapters'
require 'fog/hyperv/compute/models/network_adapter_vlan'
require 'fog/hyperv/compute/models/hard_drive'
require 'fog/hyperv/compute/models/hard_drives'
require 'fog/hyperv/compute/models/vhd'
require 'fog/hyperv/compute/models/security'
require 'fog/hyperv/compute/models/server'
require 'fog/hyperv/compute/requests/get_vm_states'
require 'fog/hyperv/compute/requests/get_vm_checkpoints'
require 'fog/hyperv/compute/requests/remove_vm_checkpoint'
require 'fog/hyperv/compute/requests/get_vm_display_summary'
require 'fog/hyperv/compute/requests/get_cluster_virtual_machine_role'
require 'fog/hyperv/compute/requests/new_vm_compound'

# The direct-mode semantics harness EXECUTES the composed direct PowerShell
# against stub cmdlets (test/powershell/direct_stub_prelude.ps1) that answer
# fixture rows and record every binding — the SCVMM harness's mirror for the
# direct surface. The client's run_cmd IS the harness: each composed script
# runs under pwsh with the real prelude, and the request's own decoder rides
# the real output, so Ruby composes, PowerShell behaves, and Ruby decodes —
# the whole seam executes. Where pwsh is absent the run skips honestly.
class UnitDirectPsSemanticsTest < Minitest::Test
  PRELUDE = File.join(__dir__, 'direct_stub_prelude.ps1')
  PWSH = ENV['PWSH'] || (system('command -v pwsh > /dev/null 2>&1') ? 'pwsh' : nil)

  VM_ID = '416e49fd-28dd-413c-9743-aa3e69e4807d'
  CP_ID = '9c1e4f2a-3b4c-4d5e-8f90-a1b2c3d4e5f6'
  NIC_ID = '3a4b5c6d-7e8f-4091-a2b3-c4d5e6f70819'
  NIC2_ID = '4b5c6d7e-8f90-4192-a2b3-c4d5e6f70820'
  # The New-VM stub's synthesized machine when no fixture row answers it.
  NEW_VM_ID = '6b7c8d9e-0f1a-4b2c-8d3e-4f5a6b7c8d9e'

  # The client whose run_cmd executes: the composed script rides pwsh against
  # the stubs, the fixtures file answers the reads, and the call log records
  # every binding. No WinRM is ever dialed — the transport seam is replaced,
  # never mocked around.
  class LiveExecClient < Fog::Hyperv::Compute::Real
    attr_accessor :fixtures, :call_log, :pwsh_bin
    attr_reader :executions, :last_stdout

    def initialize(options = {})
      @executions = 0
      super
    end

    def run_cmd(cmd, _skip_json: false, _target_computer: nil, **_options)
      @executions += 1
      harness = File.join(File.dirname(@call_log), 'harness.ps1')
      File.write(harness, "#{File.read(PRELUDE)}\n#{cmd}\n")
      env = { 'HV_SCVMM_FIXTURES' => @fixtures, 'HV_SCVMM_CALLLOG' => @call_log }
      stdout = nil
      Timeout.timeout(120) do
        stdout = IO.popen(env, [@pwsh_bin, '-NoProfile', '-File', harness], &:read)
      end
      @last_stdout = stdout
      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(stdout, '', 0)
    end

    private

    def connect(_endpoint = nil)
      @connection = Struct.new(:logger).new(Struct.new(:level).new(nil))
    end
  end

  def setup
    require_pwsh!(PWSH)
    @workspace = Dir.mktmpdir('direct-ps-semantics')
    @fixtures = File.join(@workspace, 'fixtures.json')
    @call_log = File.join(@workspace, 'calls.log')
    File.write(@call_log, '')
    @client = LiveExecClient.new(
      hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test'
    )
    @client.fixtures = @fixtures
    @client.call_log = @call_log
    @client.pwsh_bin = PWSH
  end

  def teardown
    FileUtils.remove_entry(@workspace) if @workspace
  end

  # ---- the harness seam -----------------------------------------------------

  def fixtures_for(hash)
    File.write(@fixtures, JSON.generate(hash))
  end

  def calls
    File.read(@call_log).lines.map(&:chomp)
  end

  def stdout_lines
    @client.last_stdout.to_s.lines.map(&:strip)
  end

  def reset_calls!
    File.write(@call_log, '')
  end

  def calls_for(cmdlet)
    calls.grep(/\A#{Regexp.escape(cmdlet)}(?:\s|\z)/)
  end

  # ---- the states fan-out --------------------------------------------------------

  def test_the_states_read_maps_the_fixture_rows_in_one_shell
    fixtures_for(
      'Get-VM' => [{ 'Id' => VM_ID, 'State' => 3 }, { 'Id' => NIC_ID, 'State' => 2 }]
    )

    rows = @client.get_vm_states

    assert_equal 1, @client.executions, 'the fan-out is ONE shell'
    assert_equal [{ id: VM_ID, state: :Off }, { id: NIC_ID, state: :Running }], rows
  end

  def test_an_empty_estate_answers_no_rows
    fixtures_for({})

    assert_empty @client.get_vm_states
  end

  # ---- the checkpoint pair -------------------------------------------------------

  def test_the_checkpoint_list_answers_the_rows_with_the_null_timestamp_guarded
    fixtures_for(
      'Get-VM' => [{ 'Id' => VM_ID, 'Name' => 'vm1', 'State' => 3 }],
      'Get-VMSnapshot' => [
        { 'Id' => CP_ID, 'Name' => 'cp1', 'ParentSnapshotId' => nil, 'CreationTime' => nil },
        { 'Id' => NIC2_ID, 'Name' => 'cp2', 'ParentSnapshotId' => CP_ID,
          'CreationTime' => '2026-12-10T16:30:00Z' }
      ]
    )

    rows = @client.get_vm_checkpoints(vm_id: VM_ID)

    assert_nil rows[0][:creation_time], 'a null timestamp stays null — the computed property carries its else'
    # ConvertFrom-Json reads an ISO string as a DateTime, so the projection
    # formats a REAL DateTime here: the round-trip 'o' form proves it.
    assert_equal '2026-12-10T16:30:00.0000000Z', rows[1][:creation_time]
    assert_equal CP_ID, rows[1][:parent_snapshot_id]
  end

  def test_the_checkpoint_remove_answers_the_hit_verdict
    fixtures_for(
      'Get-VM' => [{ 'Id' => VM_ID, 'Name' => 'vm1', 'State' => 3 }],
      'Get-VMSnapshot' => [{ 'Id' => CP_ID, 'Name' => 'cp1' }]
    )

    assert @client.remove_vm_checkpoint(vm_id: VM_ID, id: CP_ID)
    assert_equal 1, calls_for('Remove-VMSnapshot').size, 'the remover rides the checkpoint object'
    assert_includes calls_for('Remove-VMSnapshot').first, 'VMSnapshot',
                    'the remover binds the real Windows parameter name'
  end

  def test_the_checkpoint_remove_raises_on_the_miss_verdict
    fixtures_for(
      'Get-VM' => [{ 'Id' => VM_ID, 'Name' => 'vm1', 'State' => 3 }],
      'Get-VMSnapshot' => [{ 'Id' => '11111111-1111-4111-8111-111111111111', 'Name' => 'cp-x' }]
    )

    assert_raises(Fog::Hyperv::Errors::ServiceError) { @client.remove_vm_checkpoint(vm_id: VM_ID, id: CP_ID) }
    assert_empty calls_for('Remove-VMSnapshot'), 'the miss never runs the remover'
  end

  # ---- the display batch ---------------------------------------------------------

  def test_the_display_batch_answers_every_leg_and_pairs_the_vlans
    fixtures_for(
      'Get-VM' => [{ 'Id' => VM_ID, 'Name' => 'vm1', 'Generation' => 2, 'State' => 3 }],
      'Get-VMFirmware' => [{ 'SecureBoot' => 'On' }],
      'Get-VMNetworkAdapter' => [
        { 'Id' => NIC_ID, 'Name' => 'eth0', 'MacAddress' => '00155D000101' },
        { 'Id' => NIC2_ID, 'Name' => 'eth1', 'MacAddress' => '00155D000102' }
      ],
      'Get-VMHardDiskDrive' => [{ 'Id' => 'SCSI:0:0', 'Name' => 'disk', 'Path' => '/tmp/vm1/disk.vhdx' }],
      'Get-VHD' => [{ 'Path' => '/tmp/vm1/disk.vhdx', 'Size' => 42 }],
      'Get-VMNetworkAdapterVlan' => [{ 'OperationMode' => 'Access', 'AccessVlanId' => 20 }],
      'Get-VMSecurity' => [{ 'TpmEnabled' => true, 'KsdEnabled' => false }]
    )

    reply = @client.get_vm_display_summary(vm_id: VM_ID)

    assert_equal 1, @client.executions, 'the whole page is ONE shell'
    assert_equal 1, reply[:firmware].size
    assert_equal 'On', reply[:firmware].first[:secure_boot], 'the firmware row rides the projection'
    assert_equal 2, reply[:network_adapters].size
    assert_equal 42, reply[:vhds].first[:size], 'the disk read rides the drive path'
    assert_equal 2, reply[:vlans].size, 'each adapter was asked for its own row'
    by_adapter = reply[:vlans].to_h { |row| [row[:adapter_id], row] }

    assert_equal 20, by_adapter[NIC_ID][:access_vlan_id]
    assert_equal 20, by_adapter[NIC2_ID][:access_vlan_id]
    assert_equal 'Access', by_adapter[NIC_ID][:operation_mode]
    assert reply[:security][:tpm_enabled], 'the security row rides bare — one per machine'
    refute reply[:security][:ksd_enabled]
    assert_equal 2, calls_for('Get-VMNetworkAdapterVlan').size
    assert_equal 1, calls_for('Get-VMSecurity').size, 'the security row is asked once, of the machine'
  end

  def test_a_machine_without_adapters_answers_an_empty_section
    fixtures_for('Get-VM' => [{ 'Id' => VM_ID, 'Name' => 'vm1', 'Generation' => 1 }],
                 'Get-VMNetworkAdapter' => [])

    reply = @client.get_vm_display_summary(vm_id: VM_ID)

    assert_equal [], reply[:network_adapters], 'nil would mean the read failed and cost a second read'
  end

  def test_a_failed_leg_degrades_its_section_to_nil_and_the_batch_answers
    fixtures_for(
      'Get-VM' => [{ 'Id' => VM_ID, 'Name' => 'vm1', 'Generation' => 2 }],
      'Get-VMFirmware' => [{ '__throw' => 'the firmware cmdlet is not installed' }],
      'Get-VMNetworkAdapter' => [{ 'Id' => NIC_ID, 'Name' => 'eth0' }],
      'Get-VMHardDiskDrive' => [{ 'Id' => 'SCSI:0:0', 'Path' => '/tmp/vm1/disk.vhdx' }]
    )

    reply = @client.get_vm_display_summary(vm_id: VM_ID)

    assert_nil reply[:firmware], 'the failed leg answers nil — the lazy read serves it'
    assert_equal ['eth0'], reply[:network_adapters].map { |row| row[:name] }
    assert_kind_of Array, reply[:hard_drives]
  end

  def test_a_generation_one_machine_is_never_asked_for_security
    fixtures_for(
      'Get-VM' => [{ 'Id' => VM_ID, 'Name' => 'vm1', 'Generation' => 1 }],
      'Get-VMNetworkAdapter' => [{ 'Id' => NIC_ID }]
    )

    reply = @client.get_vm_display_summary(vm_id: VM_ID)

    assert_empty calls_for('Get-VMSecurity'), 'a generation 1 machine has no security row to answer'
    assert_nil reply[:security]
  end

  # ---- the compound create -------------------------------------------------------

  def test_the_compound_create_runs_the_whole_chain_and_answers_the_rows
    fixtures_for(
      'Get-VMNetworkAdapter' => [{ 'Id' => NIC_ID, 'Name' => 'Network Adapter',
                                   'MacAddress' => '00155D0A0B0C' }],
      'Get-VMHardDiskDrive' => [{ 'Id' => 'SCSI:0:0', 'Name' => 'd1', 'Path' => '/tmp/vm1/d1.vhdx' }],
      'Get-ClusterGroup' => [{ 'VMId' => NEW_VM_ID, 'Name' => 'vm1', 'GroupType' => 'VirtualMachine',
                               'AutoFailbackType' => 0 }]
    )

    reply = @client.new_vm_compound(
      name: 'vm1', path: '/tmp/vm1', generation: 2,
      memory_startup: 2_147_483_648, dynamic_memory_enabled: true, processor_count: 2,
      firmware_secure_boot: true, tpm_enabled: true,
      network_adapters: [{ name: 'nic-1', switch_name: 'sw0', static_mac_address: '00155D0A0B0C',
                           vlan_mode: 'Access', vlan_id: 20 }],
      hard_drives: [{ path: '/tmp/vm1/d1.vhdx', size_bytes: 536_870_912 }],
      cluster_role: true, auto_failback: true, start: true
    )

    assert_equal 'vm1', reply[:vm][:name]
    assert reply[:role_added], 'the role add is proven by its re-read'
    assert_equal 1, reply[:hard_drives].size

    order = calls.map { |line| line.split(' ', 2).first }
    chain = %w[New-VM Set-VM Set-VMFirmware Set-VMKeyProtector Enable-VMTPM Remove-VMNetworkAdapter
               Add-VMNetworkAdapter Set-VMNetworkAdapterVlan New-VHD Add-VMHardDiskDrive
               Add-ClusterVirtualMachineRole Start-VM]

    chain.each { |cmdlet| assert_includes order, cmdlet, "#{cmdlet} rides the chain" }
    chain.each_cons(2) do |first, second|
      assert_operator order.index(first), :<, order.index(second), "#{first} precedes #{second}"
    end

    set_line = calls_for('Set-VM').first

    assert_includes set_line, 'DynamicMemory=True', 'dynamic memory is the Set-VM switch'
    assert_includes set_line, 'MemoryStartupBytes=2147483648'
    assert_includes set_line, 'ProcessorCount=2'
    assert_includes calls_for('Set-VMNetworkAdapterVlan').first, 'Access=True'
    assert_includes calls_for('Set-VMNetworkAdapterVlan').first, 'VlanId=20'
    assert_includes calls_for('Add-VMNetworkAdapter').first, 'StaticMacAddress=00155D0A0B0C'
    assert_includes calls_for('New-VHD').first, 'Dynamic=True'
  end

  def test_a_mid_script_failure_answers_the_fog_error_with_the_step_and_the_machine
    fixtures_for('New-VHD' => [{ '__throw' => 'the volume is full' }])

    reply = @client.new_vm_compound(
      name: 'vm1', path: '/tmp/vm1',
      hard_drives: [{ path: '/tmp/vm1/d1.vhdx', size_bytes: 536_870_912 }]
    )

    assert_equal 'FOG_ERROR', reply[:error]
    assert_equal 'disks', reply[:step], 'the failing step is named'
    assert_equal NEW_VM_ID, reply[:vm_id], 'the created machine rides for the rollback'
    assert_includes reply[:message], 'the volume is full'
    assert_empty calls_for('Start-VM'), 'the machine is never started after a failed step'
  end

  # ---- the fused teardown's folder walk, on the real filesystem ------------------

  def build_teardown_server(path, name: 'vm1')
    Fog::Hyperv::Compute::Server.new(
      service: @client, id: VM_ID, name: name, path: path, computer_name: nil
    )
  end

  def test_the_fused_teardown_deletes_a_proven_folder
    Dir.mktmpdir('teardown-clean') do |root|
      folder = File.join(root, 'vm1')
      FileUtils.mkdir_p(folder)
      File.write(File.join(folder, 'vm1.vmcx'), '{}')
      File.write(File.join(folder, 'vm1.vmrs'), '')
      fixtures_for('Get-VM' => [{ 'Id' => VM_ID, 'Name' => 'vm1', 'State' => 'Off' }])

      server = build_teardown_server(folder)

      assert server.teardown(underlying: true)
      refute_path_exists folder, 'the proven folder is gone'
      assert_equal 1, calls_for('Remove-VM').size
      refute(stdout_lines.any? { |line| line.start_with?('KEPT') },
             "a proven chain answers no keep: #{stdout_lines.inspect}")
    end
  end

  def test_a_foreign_config_keeps_the_folder
    Dir.mktmpdir('teardown-foreign') do |root|
      folder = File.join(root, 'vm1')
      FileUtils.mkdir_p(folder)
      File.write(File.join(folder, 'vm1.vmcx'), '{}')
      File.write(File.join(folder, 'foreign.vmcx'), '{}')
      fixtures_for('Get-VM' => [{ 'Id' => VM_ID, 'Name' => 'vm1', 'State' => 'Off' }])

      server = build_teardown_server(folder)

      assert server.teardown(underlying: true)
      assert_path_exists folder, "a folder holding another machine's config is kept"
      assert(stdout_lines.any? { |line| line.start_with?('KEPT-FOLDER') && line.include?('FOREIGN-CONFIG') },
             "the keep names its reason: #{stdout_lines.inspect}")
    end
  end

  def test_a_nested_reparse_keeps_the_folder
    Dir.mktmpdir('teardown-reparse') do |root|
      folder = File.join(root, 'vm1')
      FileUtils.mkdir_p(folder)
      File.write(File.join(folder, 'vm1.vmcx'), '{}')
      File.symlink(root, File.join(folder, 'link'))
      fixtures_for('Get-VM' => [{ 'Id' => VM_ID, 'Name' => 'vm1', 'State' => 'Off' }])

      server = build_teardown_server(folder)

      assert server.teardown(underlying: true)
      assert_path_exists folder, 'a folder with a nested junction is kept — its target holds the bytes'
      assert(stdout_lines.any? { |line| line.start_with?('KEPT-FOLDER') && line.include?('NESTED-REPARSE') },
             "the keep names the nested reparse: #{stdout_lines.inspect}")
    end
  end

  def test_an_absent_folder_answers_no_verdict_and_deletes_nothing
    Dir.mktmpdir('teardown-absent') do |root|
      folder = File.join(root, 'vm1')
      fixtures_for('Get-VM' => [{ 'Id' => VM_ID, 'Name' => 'vm1', 'State' => 'Off' }])

      server = build_teardown_server(folder)

      assert server.teardown(underlying: true)
      refute_path_exists folder
      assert_equal 1, calls_for('Remove-VM').size, 'the machine still unregisters'
      refute(stdout_lines.any? { |line| line.start_with?('KEPT') },
             "absence is not a keep: #{stdout_lines.inspect}")
    end
  end

  # The shape the platform's Remove-VM leaves behind: the config files gone
  # with the registration, the empty directory tree standing. The unregister
  # runs before the walk in the same shell, so the walk must read that state
  # as this destroy's own husk — no file remains, nothing foreign can — and
  # delete it; keeping it would strand the folder on every clustered destroy.
  def test_the_fused_teardown_deletes_the_husk_the_unregister_left
    Dir.mktmpdir('teardown-husk') do |root|
      folder = File.join(root, 'vm1')
      FileUtils.mkdir_p(File.join(folder, 'Virtual Machines'))
      fixtures_for('Get-VM' => [{ 'Id' => VM_ID, 'Name' => 'vm1', 'State' => 'Off' }])

      server = build_teardown_server(folder)

      assert server.teardown(underlying: true)
      refute_path_exists folder, 'the husk this destroy emptied is deleted'
      assert_equal 1, calls_for('Remove-VM').size, 'the machine still unregisters'
      refute(stdout_lines.any? { |line| line.start_with?('KEPT') },
             "an emptied folder is not a keep: #{stdout_lines.inspect}")
    end
  end

  # The husk rule's boundary: a file the destroy never accounted for is a
  # keep — the folder may hold bytes this delete was never licensed to take.
  def test_a_folder_holding_a_file_the_destroy_never_named_stays
    Dir.mktmpdir('teardown-stray') do |root|
      folder = File.join(root, 'vm1')
      FileUtils.mkdir_p(folder)
      File.write(File.join(folder, 'stray.txt'), 'not this machine')
      fixtures_for('Get-VM' => [{ 'Id' => VM_ID, 'Name' => 'vm1', 'State' => 'Off' }])

      server = build_teardown_server(folder)

      assert server.teardown(underlying: true)
      assert_path_exists folder, 'a folder holding a file this delete never named is kept'
      assert(stdout_lines.any? { |line| line.start_with?('KEPT-FOLDER') && line.include?('NO-OWN-CONFIG') },
             "the keep names the unaccounted file: #{stdout_lines.inspect}")
    end
  end

  # ---- the clustered teardown's role leg ------------------------------------------

  def test_the_clustered_teardown_removes_the_role_before_the_unregister
    fixtures_for(
      'Get-VM' => [{ 'Id' => VM_ID, 'Name' => 'vm1', 'State' => 'Off' }],
      # One identity key: PS property access is case-insensitive, and a
      # VMId/VmID pair in one row is a case collision ConvertFrom-Json refuses.
      'Get-ClusterGroup' => [{ 'VmID' => VM_ID, 'Name' => 'vm1', 'GroupType' => 'VirtualMachine' }]
    )

    server = build_teardown_server('/tmp/unused')

    assert server.teardown(remove_cluster_role: true)
    order = calls.map { |line| line.split(' ', 2).first }

    assert_operator order.index('Remove-ClusterGroup'), :<, order.index('Remove-VM'),
                    'the role goes before the machine is unregistered'
    assert_includes calls_for('Remove-ClusterGroup').first, 'Force=True'
  end
end
