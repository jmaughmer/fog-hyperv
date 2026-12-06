# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/compute/requests/eject_vm_dvd_drive'

# Ejecting the installer ISO is its own request, not a set with a remembered
# previous state. The bootdisk transition wants "this drive, no media" as ONE
# idempotent step: the detach task can be retried after a partial failure (or
# after the host already dropped the media), and a request that read the drive
# first and refused when it was already empty would turn a retry into a false
# failure. Set-VMDvdDrive -Path $null is exactly that no-op-on-repeat, so this
# request is addressed by the drive Id (never "the first drive"), and it answers
# with a re-read of the ejected drive — the after state and the shape
# set_vm_dvd_drive answers, not the pre-change object -Passthru used to return.
class UnitEjectVmDvdDriveTest < Minitest::Test
  # The OfflineClient shape the contract established: connect dials nothing, run_cmdlist
  # records. The request only ever reaches run_cmdlist.
  class RecordingClient < Fog::Hyperv::Compute::Real
    attr_reader :list_calls
    attr_accessor :verdict

    def initialize(options)
      @list_calls = []
      @verdict = '{}'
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
  DRIVE_ID = 'Microsoft:416E49FD-28DD-413C-9743-AA3E69E4807D\\33972D26-7EE4-49E8-8C11-C5F761133946\\0\\1\\D'

  # The VM and drive mock_files/get_vm_dvd_drive.json carries, so the Mock tests
  # below do not depend on which test file the suite happened to load first.
  FIXTURE_VM_ID = '416e49fd-28dd-413c-9743-aa3e69e4807d'
  FIXTURE_DRIVE_ID = DRIVE_ID

  def setup
    @client = RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
  end

  def call_eject(computer_name: 'NODE2')
    @client.eject_vm_dvd_drive(vm_id: VM_ID, id: DRIVE_ID, computer_name: computer_name)
  end

  def recorded
    @client.list_calls.first
  end

  def commands
    recorded.first
  end

  # --- the Real request ---------------------------------------------------------

  def test_the_eject_addresses_one_drive_by_id_and_never_the_first_drive
    call_eject

    assert_equal ['$VM = Get-VM', { id: VM_ID }], commands[0]
    assert_equal ['$DVD = $VM | Get-VMDvdDrive', { _by_id: DRIVE_ID }], commands[1],
                 'the eject must target the drive the caller named, not whichever drive comes first'
  end

  def test_the_eject_writes_the_null_path_under_the_cluster_dance
    call_eject

    script, args = commands[2]

    assert_empty args
    expected = "$fogSwallowed = & { $WarningPreference = 'SilentlyContinue'; try { $DVD | Set-VMDvdDrive -Path $null " \
               '-ErrorAction Stop; $false } catch { if (-not $fogClustered) { throw }; ' \
               "if ($_.Exception.Message -notlike '*Update-ClusterVirtualMachineConfiguration*') { throw }; $true } }"

    assert_includes script, expected,
                    'the eject is -Path $null under the scope the nested cluster sync renders ' \
                    'through, swallowing only the sync message and flagging when it did'
    assert_includes script, "$fogClustered = (& { $WarningPreference = 'SilentlyContinue'",
                    'the dance wraps writes on machines the cluster holds, with the scoped warning ' \
                    'suppression the cluster reads use; elsewhere the cmdlet error stands'
    assert_includes script, "if ($fogSwallowed) {\n",
                    'the re-read proof runs exactly when the cluster error was swallowed'
    assert_includes script, '([string]$null)',
                    'the eject proof compares against the stringified null: bare $null would refuse every success'
    assert_operator script.index('if ($fogSwallowed) {'), :<,
                    script.index('eject_vm_dvd_drive refuses: the drive read back'),
                    'the gated proof names the eject'
    assert_operator script.index('eject_vm_dvd_drive refuses: the drive read back'), :<,
                    script.index('Update-ClusterVirtualMachineConfiguration -VMId'),
                    'the cluster is synced only onto media the proof accepted'
    assert_includes script, 'Update-ClusterVirtualMachineConfiguration -VMId ([guid]$VM.Id)',
                    'the documented post-change sync runs clustered-only, and only by VMId'
    refute_includes script, 'Passthru',
                    'the eject answers by re-read; the passthrough object measured back the pre-eject drive'
  end

  # The answer is the drive as it stands AFTER the eject, projected to the
  # fields the drive model reads — the sibling set's shape. -Passthru measured
  # back the pre-eject drive (the released file rode in it), so every caller
  # that needed the truth re-read anyway; the re-read now rides the same shell.
  def test_the_eject_answers_the_ejected_drive_by_a_projected_reread
    call_eject

    assert_equal ['$VM | Get-VMDvdDrive',
                  { _by_id: DRIVE_ID,
                    _return_fields: %i[id name vmname path controller_number controller_location] }],
                 commands[3],
                 'the after-state read names the same drive the caller named, and EMITS: ' \
                 'an assigned closing read consumes the pipeline and the request answers nil'
  end

  def test_the_always_include_mechanism_still_renders_path_null
    # The transport mechanism the eject used before the cluster dance took its
    # -Path $null into the script; models still ride it, and only the rendered
    # call is what the host sees.
    rendered = @client.send(:build_pscall, '$DVD | Set-VMDvdDrive',
                            _always_include: %i[path], path: nil, _ps_version: 5).join("\n")

    assert_includes rendered, '"Path":null',
                    'a nil argument the caller asked to always include must survive into the rendered parameters'
    assert_includes rendered, 'Set-VMDvdDrive @'
    refute_includes rendered, 'Passthru',
                    'the eject answers by re-read; the passthrough object measured back the pre-eject drive'
  end

  def test_the_eject_carries_no_existence_guard_so_a_retry_is_a_no_op
    call_eject

    assert_equal 4, commands.size,
                 'one write, one after-state re-read: a read-the-drive media check BEFORE the ' \
                 'write would make the second eject of an already-empty drive a failure; ' \
                 'Set-VMDvdDrive -Path $null repeats cleanly'
    _commands, options = recorded

    assert_nil options[:skip_json], 'the answer is the ejected drive, so the JSON must not be skipped'
    assert_equal 'NODE2', options[:target_computer]
  end

  # --- the Mock -----------------------------------------------------------------

  def test_under_a_mock_the_eject_answers_the_fixture_drive_unchanged
    Fog.mock!
    client = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')

    media = 'C:\ClusterStorage\Volume1\foreman-bootdisk\1\full-host.iso'
    client.set_vm_dvd_drive(vm_id: FIXTURE_VM_ID, id: FIXTURE_DRIVE_ID, path: media)

    ejected = client.eject_vm_dvd_drive(vm_id: FIXTURE_VM_ID, id: FIXTURE_DRIVE_ID)

    # The eject is a set with a fixed -Path $null, so the Mock is the set's
    # Mock; the fixture drive holds no media, which is also the after state a
    # real eject's re-read answers. A caller that must confirm still reads the
    # drive fresh — under the Mock that is the same fixture.
    assert_nil ejected[:path], 'the drive answers without media'
    assert_equal FIXTURE_DRIVE_ID, ejected[:id]
  ensure
    Fog.unmock!
  end

  def test_under_a_mock_a_drive_the_vm_does_not_have_answers_nil_like_the_set
    Fog.mock!
    client = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')

    assert_nil client.eject_vm_dvd_drive(vm_id: FIXTURE_VM_ID, id: 'Microsoft:NOSUCHDRIVE')
  ensure
    Fog.unmock!
  end
end
