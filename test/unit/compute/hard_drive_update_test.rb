# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/compute/models/hard_drive'
require 'fog/hyperv/compute/models/vhd'

# HardDrive#update carried two defects in the same tail. The unpersisted Vhd
# was saved AFTER Set-VMHardDiskDrive had already pointed the machine at a
# .vhdx that did not exist yet (create saves the vhd first — update did the
# reverse). And associations[:vhd] = nil was unreachable: the merge above it
# re-anchors @old, so changed?(:path) was always false by the time the line
# ran — a path change kept answering the OLD disk forever.
class UnitHardDriveUpdateTest < Minitest::Test
  VM_ID = '416e49fd-28dd-413c-9743-aa9e69e4807d'

  # The service surface update touches: both writes record, neither answers
  # a row (the tests pin ORDER and the association, not merged data).
  class FakeService
    attr_reader :calls

    def initialize
      @calls = []
    end

    def set_vm_hard_disk_drive(**args)
      @calls << [:set_drive, args]
      {}
    end

    def new_vhd(**args)
      @calls << [:new_vhd, args]
      {}
    end

    def get_vm_hard_disk_drive(**args)
      @calls << [:get_drive, args]
      {}
    end
  end

  # The vm surface a fresh Vhd's own create touches.
  class StubVm
    def build_vhd_path(name)
      "C:\\disks\\#{name}"
    end
  end

  def setup
    @service = FakeService.new
  end

  def build_drive(path: 'C:\disks\old.vhdx')
    Fog::Hyperv::Compute::HardDrive.new(
      service: @service, id: 'HD-1', vm_id: VM_ID, computer_name: 'NODE1', path: path
    )
  end

  def test_update_and_reload_use_wire_projection_fields
    drive = build_drive
    drive.controller_number = 2
    drive.save
    drive.reload

    calls = @service.calls.select { |call| %i[set_drive get_drive].include?(call.first) }

    assert_equal %i[set_drive get_drive], calls.map(&:first)

    calls.each do |call|
      fields = call.last.fetch(:_return_fields)

      %i[disk_type bus lun size].each { |field| refute_includes fields, field }
    end
  end

  # A path change drops the association — unless the vhd now IS the disk the
  # path names.
  def test_a_path_change_clears_the_stale_vhd_association
    drive = build_drive
    stale = Fog::Hyperv::Compute::Vhd.new(
      service: @service, disk_identifier: 'e07370bc-7885-4308-a1f7-e538897a834d', path: 'C:\disks\old.vhdx'
    )
    drive.vhd = stale

    drive.path = 'C:\disks\new.vhdx'
    drive.save

    assert_equal 1, @service.calls.count { |kind, _args| kind == :set_drive },
                 'the path change rides Set-VMHardDiskDrive'
    assert_nil drive.associations[:vhd],
               'the stale association must not keep answering the old disk'
  end

  # An unpersisted Vhd exists on disk BEFORE the machine is pointed at it —
  # the create ordering, matched in update.
  def test_an_unpersisted_vhd_is_created_before_the_drive_points_at_it
    drive = build_drive
    fresh = Fog::Hyperv::Compute::Vhd.new(
      service: @service, vm: StubVm.new, path: 'C:\disks\brandnew.vhdx'
    )
    drive.vhd = fresh
    drive.controller_number = 2

    drive.save

    assert_equal %i[new_vhd set_drive], @service.calls.map(&:first),
                 'the VHD is created before Set-VMHardDiskDrive names it'
    assert_same fresh, drive.associations[:vhd],
                'the fresh Vhd is the association — no path change, nothing to clear'
  end
end
