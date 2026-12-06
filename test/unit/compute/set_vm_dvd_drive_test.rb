# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/compute/requests/set_vm_dvd_drive'

# Set-VMDvdDrive's contract is the after-state: the write rides the cluster
# media dance, and the shell closes with a FRESH re-read of the drive that
# EMITS. An assigned closing read (`$DVD = ...`) consumes the whole pipeline,
# so the request would answer nil — breaking DvdDrive#update's re-anchor and
# the plugin's eject proof. The last test runs one level above the composition
# doubles: the REAL run_cmdlist composes and decodes, and only the shell is
# fake, answering with the row the closing re-read emits on a real host.
class UnitSetVmDvdDriveTest < Minitest::Test
  VM_ID = '416e49fd-28dd-413c-9743-aa3e69e4807d'
  DRIVE_ID = 'Microsoft:416E49FD-28DD-413C-9743-AA3E69E4807D\\33972D26-7EE4-49E8-8C11-C5F761133946\\0\\1\\D'
  FIELDS = %i[id name path controller_number controller_location].freeze

  # The OfflineClient shape the contract established: connect dials nothing,
  # run_cmdlist records. The request only ever reaches run_cmdlist.
  class RecordingClient < Fog::Hyperv::Compute::Real
    attr_reader :list_calls

    def initialize(options)
      @list_calls = []
      super
    end

    private

    def connect(_endpoint = nil)
      @connection = Struct.new(:logger).new(Struct.new(:level).new(nil))
    end

    def run_cmdlist(commands, **options)
      @list_calls << [commands, options]
      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('{}', '', 0)
    end
  end

  # The real run_cmdlist with a fake shell: every command is answered with the
  # configured JSON row, so the request's answer travels the real decode path.
  class FakeShellClient < Fog::Hyperv::Compute::Real
    attr_reader :scripts
    attr_accessor :shell_stdout

    def initialize(options)
      @scripts = []
      @shell_stdout = '{}'
      super
    end

    private

    def connect(_endpoint = nil)
      @connection = Struct.new(:logger).new(Struct.new(:level).new(nil))
    end

    def connection(_host = nil)
      @connection
    end

    def open_reusable_shell(_conn)
      FakeShell.new(self)
    end
  end

  class FakeShell
    def initialize(client)
      @client = client
    end

    def run(payload)
      @client.scripts << payload
      stdout = if payload.include?('$fogShort')
                 # The discovery probe answers "short;fqdn;major;minor" — the
                 # real path by which ps_version is settled before any pscall.
                 'NODE2;node2.example.com;5;1'
               else
                 @client.shell_stdout
               end
      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(stdout, '', 0)
    end
  end

  def setup
    @client = RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
  end

  def commands
    @client.list_calls.first.first
  end

  def call_set(client = @client)
    client.set_vm_dvd_drive(vm_id: VM_ID, id: DRIVE_ID, computer_name: 'NODE2',
                            path: 'C:\\VMs\\boot.iso', _return_fields: FIELDS)
  end

  def test_the_set_closes_with_an_emitting_reread_not_an_assignment
    call_set

    assert_equal ['$VM = Get-VM', { id: VM_ID }], commands[0]
    assert_equal ['$DVD = $VM | Get-VMDvdDrive', { _by_id: DRIVE_ID }], commands[1],
                 'the lookup keeps its assignment: it binds $DVD for the write'
    assert_equal ['$VM | Get-VMDvdDrive', { _by_id: DRIVE_ID, _return_fields: FIELDS }], commands[3],
                 'the closing re-read emits: an assigned closing read consumes the pipeline and answers nil'
  end

  def test_the_media_only_write_rides_the_cluster_dance
    call_set

    write, write_args = commands[2]

    assert_includes write, 'Set-VMDvdDrive -Path'
    assert_empty write_args
  end

  def test_the_set_answers_the_reloaded_drive_through_the_real_run_cmdlist
    shell_client = FakeShellClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
    shell_client.shell_stdout = Fog::JSON.encode(
      'Id' => DRIVE_ID, 'Name' => 'DVD Drive', 'Path' => 'C:\\VMs\\boot.iso',
      'ControllerNumber' => 0, 'ControllerLocation' => 1
    )

    answer = call_set(shell_client)

    refute_nil answer, 'the closing re-read answers the projected row, not nil'
    assert_equal({ id: DRIVE_ID, name: 'DVD Drive', path: 'C:\\VMs\\boot.iso',
                   controller_number: 0, controller_location: 1 }, answer)
  end
end
