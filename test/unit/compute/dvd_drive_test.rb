# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/compute/models/dvd_drive'
require 'fog/hyperv/compute/requests/set_vm_dvd_drive'

class UnitDvdDriveTest < Minitest::Test
  # The request is stood in for by a plain object with the one method on it: the
  # minitest the RPM set ships is too old for Object#stub to forward keyword
  # arguments, and the arguments are the whole point of these tests
  class FakeCompute
    attr_reader :options

    def add_vm_dvd_drive(**options)
      @options = options
      {}
    end
  end

  def test_create_sends_the_controller_it_was_given
    service = FakeCompute.new
    Fog::Hyperv::Compute::DvdDrive.new(
      service: service,
      vm_id: '9A2F1D3E-1111-2222-3333-444455556666',
      controller_number: 1,
      controller_location: 0,
      path: 'C:\images\boot.iso'
    ).create

    assert_equal 1, service.options[:controller_number]
    assert_equal 0, service.options[:controller_location]
  end

  # The typo this was written for read controller_numbere, so the drive was built
  # on a controller nobody had asked for
  def test_create_sends_no_option_of_that_name
    service = FakeCompute.new
    Fog::Hyperv::Compute::DvdDrive.new(
      service: service,
      vm_id: '9A2F1D3E-1111-2222-3333-444455556666',
      controller_number: 1,
      path: 'C:\images\boot.iso'
    ).create

    assert_empty service.options.keys.grep(/numbere/)
  end

  # The media-write seam: the request decides between the plain cmdlet and the
  # cluster dance from the option shape alone, and the model always reaches it
  # through update. The real transport is stood in for at the run_cmdlist seam
  # so the recorded COMMANDS are what these tests read.
  class RecordingDvdService < Fog::Hyperv::Compute::Real
    attr_reader :list_calls

    def initialize(*)
      @list_calls = []
      super
    end

    private

    def connect(_endpoint = nil)
      @connection = Struct.new(:logger).new(Struct.new(:level).new(nil))
    end

    def run_cmdlist(commands, **options)
      @list_calls << [commands, options]
      # The closing re-read's row, in the shape the single-drive read answers.
      { id: DRIVE_ID, vm_id: DRIVE_VM, name: 'DVD Drive', path: nil, controller_number: 0, controller_location: 1 }
    end
  end

  DRIVE_VM = '9A2F1D3E-1111-2222-3333-444455556666'
  DRIVE_ID = 'Microsoft:416E49FD-1111-2222-3333-444455556666\\0\\1\\D'

  def recording_service
    RecordingDvdService.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
  end

  def recorded_script(service)
    commands, = service.list_calls.first
    commands.map { |command, _args| command }.join("\n")
  end

  def loaded_drive(service, **over)
    Fog::Hyperv::Compute::DvdDrive.new(
      service: service, id: DRIVE_ID, vm_id: DRIVE_VM,
      computer_name: 'HOST01.example.com', path: nil, **over
    )
  end

  def test_set_without_a_path_key_is_the_plain_cmdlet_never_a_null_write
    service = recording_service
    service.set_vm_dvd_drive(id: DRIVE_ID, vm_id: DRIVE_VM)

    commands, = service.list_calls.first

    assert_equal ['$DVD | Set-VMDvdDrive', {}], commands[2],
                 'no path key is not an eject request: the parameterless cmdlet changes nothing'
    refute_includes recorded_script(service), 'Set-VMDvdDrive -Path $null'
  end

  def test_a_direct_path_nil_rides_the_dance_and_proves_the_eject
    service = recording_service
    service.set_vm_dvd_drive(id: DRIVE_ID, vm_id: DRIVE_VM, path: nil)

    script = recorded_script(service)

    assert_includes script, '$fogSwallowed = & {'
    assert_includes script, 'if ($fogSwallowed) {'
    assert_includes script, 'set_vm_dvd_drive refuses: the drive read back',
                    'a direct null write names the set in its conditional proof'
  end

  def test_model_update_sends_the_cluster_dance
    service = recording_service
    drive = loaded_drive(service)
    drive.path = 'C:\VMs\boot.iso'
    drive.save

    script = recorded_script(service)

    assert_includes script, 'Update-ClusterVirtualMachineConfiguration',
                    'the model media write rides the cluster dance like every other media write'
    refute_includes script, '-AllowUnverifiedPaths',
                    'the unset model flag is not a request'
  end

  def test_model_update_with_unverified_paths_presses_the_flag_inside_the_dance
    service = recording_service
    drive = loaded_drive(service, allow_unverified_paths: true)
    drive.path = 'C:\VMs\boot.iso'
    drive.save

    script = recorded_script(service)

    assert_includes script, "Set-VMDvdDrive -Path 'C:\\VMs\\boot.iso' -AllowUnverifiedPaths -ErrorAction Stop"
    assert_includes script, 'Update-ClusterVirtualMachineConfiguration'
  end
end
