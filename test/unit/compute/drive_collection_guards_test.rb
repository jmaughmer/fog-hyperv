# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/compute/models/floppy_drive'
require 'fog/hyperv/compute/models/floppy_drives'
require 'fog/hyperv/compute/models/dvd_drive'
require 'fog/hyperv/compute/models/dvd_drives'
require 'fog/hyperv/compute/models/hard_drive'
require 'fog/hyperv/compute/models/hard_drives'
require 'fog/hyperv/compute/models/com_port'
require 'fog/hyperv/compute/models/com_ports'

# A GUID-addressed collection must not answer get(nil) with the VM's first
# row: no filter means the read answers EVERYTHING, and the collection's
# .first then picks a wrong object — a silent wrong-drive answer. Three of
# the four collections refused the blank; the floppy collection was the
# outlier with no guard at all.
class UnitDriveCollectionGuardsTest < Minitest::Test
  VM_ID = '416e49fd-28dd-413c-9743-aa9e69e4807d'
  DRIVE_ID = 'Microsoft:416E49FD-28DD-413C-9743-AA3E69E4807D\\' \
             '8F0D2762-0B00-4E04-AF4F-19010527CB93\\0\\0\\D'

  class FakeDriveService
    attr_reader :calls

    def initialize
      @calls = []
    end

    %i[get_vm_floppy_disk_drive get_vm_dvd_drive get_vm_hard_disk_drive get_vm_com_port].each do |verb|
      define_method verb do |**args|
        @calls << [verb, args]
        { id: DRIVE_ID, vm_id: VM_ID, computer_name: 'mock-host' }
      end
    end
  end

  def setup
    @service = FakeDriveService.new
  end

  def test_every_guid_addressed_collection_refuses_a_missing_identity
    [
      Fog::Hyperv::Compute::FloppyDrives,
      Fog::Hyperv::Compute::DvdDrives,
      Fog::Hyperv::Compute::HardDrives,
      Fog::Hyperv::Compute::ComPorts
    ].each do |klass|
      collection = klass.new(service: @service, vm_id: VM_ID)

      [nil, ''].each do |id|
        assert_raises(ArgumentError, "#{klass} must refuse #{id.inspect}") { collection.get(id) }
      end
    end

    assert_empty @service.calls, 'a refused lookup never reaches the wire'
  end

  # The floppy leg also pins the identifier fold: the collection rides the
  # lookup as _by_id:, and the request folds either shape onto one keyword
  # before the call (the same fold the cluster lookup rides).
  def test_a_real_identity_rides_the_lookup
    collection = Fog::Hyperv::Compute::FloppyDrives.new(service: @service, vm_id: VM_ID)

    drive = collection.get(DRIVE_ID)

    _verb, args = @service.calls.first

    assert_equal DRIVE_ID, drive.id
    assert_equal DRIVE_ID, args[:_by_id], 'the identity rides the filter keyword the request folds'
  end
end
