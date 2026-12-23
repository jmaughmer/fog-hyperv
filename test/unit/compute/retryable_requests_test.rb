# frozen_string_literal: true

require 'test_helper'

require_relative '../../support/recording_client'
require_relative '../../support/cluster_mutation_harness'

require 'fog/hyperv/compute/requests/new_vm'
require 'fog/hyperv/compute/requests/new_vhd'
require 'fog/hyperv/compute/requests/add_vm_network_adapter'
require 'fog/hyperv/compute/requests/add_vm_hard_disk_drive'
require 'fog/hyperv/compute/requests/add_vm_dvd_drive'
require 'fog/hyperv/compute/requests/convert_vm_network_adapter'
require 'fog/hyperv/compute/requests/get_vm'
require 'fog/hyperv/compute/models/network_adapter'
require 'fog/hyperv/compute/models/hard_drive'

# The family test below drives the whole removal/rename mutator list, and
# fog-core requires a provider's request files only when the service class is
# first instantiated — a bare Real subclass never travels that path. The suite
# loads them via sibling files, but this file must not ride the random seed:
# the declaration load is triggered here, as get_vm_target_test.rb does.
Fog::Hyperv::Compute.send(:setup_requirements)

# `runs` counts round trips that RETURNED, and the whole joined script is ONE
# round trip — so a response lost after the host executed the script re-ran it
# end to end, duplicating whatever it mutated. The mutating requests now
# declare themselves retryable: false, and the shell guard honors the
# declaration.
class UnitRetryableRequestsTest < Minitest::Test
  VM_ID = '1c51c4ee-df90-4cee-a9f7-218888711248'

  # A shell that fails its first N runs with the error class the guard
  # recognizes as a lost shell, then answers.
  class FlakyShell
    attr_reader :runs

    def initialize(failures:)
      @failures = failures
      @runs = 0
    end

    def run(_script)
      @runs += 1
      raise Errno::ECONNRESET if @runs <= @failures

      'OK'
    end

    def close; end
  end

  class FakeConn
    def initialize(shell)
      @shell = shell
    end

    def shell(_type)
      @shell
    end
  end

  # A connection whose shell can be swapped between calls — the eviction test
  # replaces the corpse with a fresh runspace on the SAME connection object.
  class SwappableConn
    attr_writer :shell

    def initialize(shell)
      @shell = shell
    end

    def shell(_type)
      @shell
    end
  end

  # connect is stubbed: the guard under test never dials, it drives the shell
  # registry directly. The guard is a private mixin method with no public seam
  # that can lose a response mid-call — the send is the test, as the AST file's
  # private-builder exception is.
  class GuardClient < Fog::Hyperv::Compute::Real
    def connect(_endpoint = nil)
      nil
    end
  end

  class DriveService
    attr_reader :args

    def add_vm_hard_disk_drive(**args)
      @args = args
      {}
    end
  end

  def setup
    @client = TestSupport::RecordingClient.new(
      hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
      hyperv_username: 'test',
      hyperv_password: 'test'
    )
  end

  # --- the mutating requests declare themselves unretryable --------------------

  def test_the_mutating_requests_declare_themselves_unretryable
    @client.new_vm(name: 'vm1')
    @client.new_vhd(path: 'C:\\VMs\\vm1\\vm1.vhdx', size_bytes: 536_870_912)
    @client.add_vm_network_adapter(vm_id: VM_ID)
    @client.add_vm_hard_disk_drive(vm_id: VM_ID, path: 'C:\\VMs\\vm1\\a.vhdx')
    @client.add_vm_dvd_drive(vm_id: VM_ID)
    # The convert compound raises on a rowless answer; any row rides.
    @client.answer = { id: 'Microsoft:1' }
    @client.convert_vm_network_adapter(vm_id: VM_ID, id: 'Microsoft:1')

    mutating = @client.recorded_shells.select do |_kind, _subject, options|
      options.key?(:_retryable) || options.key?(:retryable)
    end

    assert_equal 6, mutating.size, 'one call per mutating request (the two-arm NIC add rides its vm arm here)'
    flags = mutating.map { |_kind, _subject, options| options.fetch(:_retryable) { options[:retryable] } }

    assert_equal Array.new(6, false), flags, 'every mutating call is declared unretryable'
  end

  def test_the_management_arm_of_the_nic_add_is_unretryable_too
    @client.add_vm_network_adapter(management_os: true)

    _kind, _cmd, options = @client.recorded_shells.first

    # rubocop:disable-next Minitest/RefuteFalse -- the pin is the explicit false: a
    # missing key (nil) must not pass, and refute would let it through.
    assert_equal false, options[:_retryable]
  end

  # The removal/rename/switch family and the destructive file delete are all
  # writes a lost response must never repeat: each declares itself explicitly.
  # The compound create joins the family — a retried create builds the machine
  # twice — and the checkpoint remove with it.
  def test_the_removal_rename_and_switch_family_declares_itself_unretryable
    @client.exec_answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(
      '{"removed": true, "error": null}', '', 0
    )
    @client.remove_vm(id: VM_ID)
    @client.remove_vm_switch(id: '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709')
    @client.remove_vm_dvd_drive(id: '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709', vm_id: VM_ID)
    @client.remove_vm_hard_disk_drive(vm_id: VM_ID, id: '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709')
    @client.remove_vm_network_adapter(id: '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709', vm_id: VM_ID)
    @client.rename_vm_network_adapter(id: '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709', new_name: 'nic1', vm_id: VM_ID)
    @client.rename_vm_switch(id: '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709', new_name: 'sw1')
    @client.restart_vm(id: VM_ID)
    @client.remove_item(path: 'C:\\VMs\\vm1\\a.vhdx')
    @client.new_vm_switch(name: 'sw1', switch_type: 'Private')
    @client.add_cluster_virtual_machine_role(id: VM_ID)
    @client.remove_vm_checkpoint(vm_id: VM_ID, id: '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709')
    @client.exec_answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(
      '{"vm": {"Id": "7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709"}}', '', 0
    )
    @client.new_vm_compound(name: 'vm1', path: 'C:\\VMs\\vm1')

    flags = @client.recorded_shells.map do |_kind, _subject, options|
      options.fetch(:_retryable) { options[:retryable] }
    end

    assert_equal 13, @client.recorded_shells.size, 'one call per mutator'
    assert_equal Array.new(13, false), flags, 'every mutator is declared unretryable'
  end

  # --- the SCVMM seam declares both sides ---------------------------------------

  def test_the_scvmm_seam_declares_reads_retryable_and_mutators_unretryable
    client = TestSupport::RecordingClient.new(
      hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test',
      hyperv_management_mode: :scvmm
    )
    client.exec_answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('{}', '', 0)

    client.get_scvmm_server_info
    client.get_scvmm_fabric
    client.get_scvmm_vm(id: VM_ID)
    client.get_scvmm_vm_display_summary(id: VM_ID)
    client.get_scvmm_vm_checkpoints(id: VM_ID)
    client.get_scvmm_job(id: '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709')
    client.refresh_scvmm_vm(id: VM_ID)
    client.start_scvmm_vm(id: VM_ID)
    client.remove_scvmm_vm(id: VM_ID)
    client.remove_scvmm_vm_checkpoint(id: VM_ID, checkpoint_id: '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709')
    client.finish_scvmm_vm(id: VM_ID)
    client.edit_scvmm_vm_devices(
      id: VM_ID,
      hard_drives: [{ action: 'remove', hard_disk_drive_id: '5c6d7e8f-9a0b-41c2-d3e4-f5a6b7c8d9e0' }]
    )

    read_flags, write_flags = client.recorded_shells.each_with_object([[], []]) do |entry, (reads, writes)|
      options = entry.last
      (options[:_retryable] ? reads : writes) << options[:_retryable]
    end

    assert_equal Array.new(7, true), read_flags, 'every SCVMM read opts into the one retry'
    assert_equal Array.new(5, false), write_flags,
                 'every SCVMM mutator rides the default: unretryable — the finisher and the device edit included'
  end

  # --- a read keeps the retry (it is idempotent) --------------------------------

  def test_a_plain_read_does_not_declare_itself_unretryable
    @client.get_vm(id: VM_ID)

    _kind, _cmd, options = @client.recorded_shells.first

    refute options.key?(:_retryable), 'a read rides the default: retrying a read is safe'
  end

  # --- the guard honors the declaration ------------------------------------------

  def test_an_unretryable_call_does_not_repeat_a_lost_shell
    shell = FlakyShell.new(failures: 1)
    client = GuardClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
                             hyperv_username: 'test', hyperv_password: 'test')

    assert_raises(Errno::ECONNRESET) do
      client.send(:with_reusable_shell, FakeConn.new(shell), retryable: false) { |run| run.call('x') }
    end

    assert_equal 1, shell.runs, 'the lost response was not re-executed'
  end

  def test_a_retryable_call_reopens_a_lost_shell_once
    shell = FlakyShell.new(failures: 1)
    client = GuardClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
                             hyperv_username: 'test', hyperv_password: 'test')

    answer = client.send(:with_reusable_shell, FakeConn.new(shell), retryable: true) { |run| run.call('x') }

    assert_equal 'OK', answer, 'the reopened shell answered the retry'
    assert_equal 2, shell.runs, 'an idempotent caller may take the one retry'
  end

  # A dead runspace is evicted on the spot whether or not THIS call may retry:
  # the next caller opens a fresh shell instead of inheriting the corpse.
  def test_an_unretryable_shell_lost_error_evicts_the_dead_shell
    dead = FlakyShell.new(failures: 100)
    conn = SwappableConn.new(dead)
    client = GuardClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
                             hyperv_username: 'test', hyperv_password: 'test')

    assert_raises(Errno::ECONNRESET) do
      client.send(:with_reusable_shell, conn, retryable: false) { |run| run.call('x') }
    end

    fresh = FlakyShell.new(failures: 0)
    conn.shell = fresh
    answer = client.send(:with_reusable_shell, conn, retryable: false) { |run| run.call('x') }

    assert_equal 'OK', answer, 'the second call rode a fresh shell'
    assert_equal 1, fresh.runs, 'the fresh shell ran exactly once — the dead one was gone, not retried'
  end

  def test_vm_device_mutations_emit_the_cluster_sync
    device_id = '7ea3b4c5-d6e7-4f80-91a2-b3c4d5e6f709'
    calls = [
      -> { @client.add_vm_hard_disk_drive(vm_id: VM_ID, path: 'C:\\VMs\\vm1\\a.vhdx') },
      -> { @client.remove_vm_hard_disk_drive(vm_id: VM_ID, id: device_id) },
      -> { @client.add_vm_network_adapter(vm_id: VM_ID) },
      -> { @client.remove_vm_network_adapter(vm_id: VM_ID, id: device_id) }
    ]

    calls.each do |call|
      @client.recorded_shells.clear
      call.call

      assert_equal 1, @client.recorded_shells.size
      kind, commands, = @client.recorded_shells.first

      assert_equal :run_cmdlist, kind
      script = commands.map(&:first).join("\n")

      assert_includes script, 'Update-ClusterVirtualMachineConfiguration -VMId'
    end
  end

  def test_device_adds_project_the_requested_fields_on_the_emitting_read
    fields = %i[id name]
    calls = [
      -> { @client.add_vm_hard_disk_drive(vm_id: VM_ID, path: 'C:\\VMs\\vm1\\a.vhdx', _return_fields: fields) },
      -> { @client.add_vm_network_adapter(vm_id: VM_ID, _return_fields: fields) }
    ]

    calls.each do |call|
      @client.recorded_shells.clear
      call.call

      _kind, commands, = @client.recorded_shells.first

      assert_equal fields, commands.last.last[:_return_fields],
                   'the closing read must carry the projection used by the normal write path'
    end
  end

  def test_hard_drive_create_excludes_scvmm_only_projection_fields
    service = DriveService.new
    drive = Fog::Hyperv::Compute::HardDrive.new(
      service: service, vm_id: VM_ID, path: 'C:\\VMs\\vm1\\a.vhdx'
    )
    drive.create

    fields = service.args.fetch(:_return_fields)
    scvmm_only = Fog::Hyperv::Compute::HardDrive::SCVMM_ONLY_ATTRIBUTES

    refute_predicate(fields & scvmm_only, :any?, 'SCVMM-only fields must not become null direct-wire properties')
  end

  def cluster_mutation_harness
    pwsh = ENV['PWSH'] || (system('command -v pwsh > /dev/null 2>&1') ? 'pwsh' : nil)
    require_pwsh!(pwsh)
    TestSupport::ClusterMutationHarness.new(pwsh)
  end

  def execute_add(call, env = {})
    @client.recorded_shells.clear
    @client.define_singleton_method(:ps_version) { { major: 5 } }
    call.call
    _kind, commands, = @client.recorded_shells.first
    harness = cluster_mutation_harness
    harness.execute(harness.render(commands, @client), env)
  end

  def test_add_requests_keep_projection_on_normal_and_cluster_error_paths
    calls = [
      [-> { @client.add_vm_hard_disk_drive(vm_id: VM_ID, path: 'C:\\VMs\\vm1\\a.vhdx', _return_fields: %i[id path]) }, %w[Id Path]],
      [-> { @client.add_vm_network_adapter(vm_id: VM_ID, _return_fields: %i[id name]) }, %w[Id Name]]
    ]

    calls.each do |call, fields|
      [false, true].each do |clustered|
        result = execute_add(call, 'FOG_TEST_CLUSTERED' => clustered ? '1' : '0',
                                   'FOG_TEST_WRITE_ERROR' => clustered ? 'cluster' : '',
                                   'FOG_TEST_PATH' => 'C:\\VMs\\vm1\\a.vhdx')

        assert_predicate result.status, :success?, result.stderr

        row = Fog::JSON.decode(result.stdout)

        assert_equal fields.sort, row.keys.sort

        assert_equal clustered ? ['sync'] : [], result.calls
      end
    end
  end

  def test_clustered_mutation_rethrows_unrelated_errors_and_failed_proofs
    call = -> { @client.add_vm_hard_disk_drive(vm_id: VM_ID, path: 'C:\\VMs\\vm1\\a.vhdx', _return_fields: %i[id path]) }
    other = execute_add(call, 'FOG_TEST_CLUSTERED' => '1', 'FOG_TEST_WRITE_ERROR' => 'other')

    refute_predicate other.status, :success?

    assert_includes other.stderr, 'unrelated failure'

    missing = execute_add(call, 'FOG_TEST_CLUSTERED' => '1', 'FOG_TEST_WRITE_ERROR' => 'cluster',
                                'FOG_TEST_PROOF_MISSING' => '1')

    refute_predicate missing.status, :success?

    assert_includes missing.stderr, 'added drive not found on re-read'
  end
end
