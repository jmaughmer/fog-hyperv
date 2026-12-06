# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/compute/models/vhd'
require 'fog/hyperv/compute/requests/new_vhd'

# New-VHD's parameter sets are not interchangeable: the source-disk sets
# (-SourceDisk) REFUSE -SizeBytes, every set needs -Path, and the
# Differencing set takes an OPTIONAL -SizeBytes — omit it to inherit the
# parent's sizing. fog used to send a size unconditionally (the 32 GiB
# default made "not set" indistinguishable from "asked for"), and a
# disk_number-only create missed the mandatory -Path.
#
# vhd_ext compared a Symbol to Strings, so :VHDSet and :Unknown produced
# .vhdset / .unknown filenames — the comparisons were always false.
class UnitVhdCreateTest < Minitest::Test
  # The service surface create touches: new_vhd records and answers nothing.
  class FakeVhdService
    attr_reader :calls

    def initialize
      @calls = []
    end

    def new_vhd(**args)
      @calls << args
      {}
    end
  end

  # The vm surface create touches: a path builder for the basename join.
  class StubVm
    def build_vhd_path(name)
      "C:\\ClusterStorage\\Volume1\\web1\\#{name}"
    end
  end

  def setup
    @service = FakeVhdService.new
  end

  def last_call
    @service.calls.last
  end

  def test_a_dynamic_create_carries_its_size
    vhd = Fog::Hyperv::Compute::Vhd.new(service: @service, vm: StubVm.new, path: 'C:\disks\dyn.vhdx')

    vhd.create

    assert_equal 32 * 1024 * 1024 * 1024, last_call[:size_bytes],
                 'the default size rides the set that mandates it'
  end

  def test_a_fixed_create_carries_its_size
    vhd = Fog::Hyperv::Compute::Vhd.new(service: @service, vm: StubVm.new, vhd_type: :Fixed,
                                        path: 'C:\disks\fix.vhdx', size: 1024)

    vhd.create

    assert_equal 1024, last_call[:size_bytes]
  end

  # The Differencing set's -SizeBytes is optional: a create that did not ask
  # for a size omits it and inherits the parent's sizing. The raw attributes
  # hash is the honest signal — the reader synthesizes the 32 GiB default.
  def test_a_differencing_create_without_an_explicit_size_omits_it
    vhd = Fog::Hyperv::Compute::Vhd.new(
      service: @service, vm: StubVm.new, vhd_type: :Differencing,
      parent_path: 'C:\disks\parent.avhdx', path: 'C:\disks\child.vhdx'
    )

    vhd.create

    refute last_call.key?(:size_bytes),
           'an unasked-for size must not be forced onto the parent'
  end

  def test_a_differencing_create_with_an_explicit_size_carries_it
    vhd = Fog::Hyperv::Compute::Vhd.new(
      service: @service, vm: StubVm.new, vhd_type: :Differencing,
      parent_path: 'C:\disks\parent.avhdx', path: 'C:\disks\child.vhdx', size: 2048
    )

    vhd.create

    assert_equal 2048, last_call[:size_bytes]
  end

  # The source-disk sets refuse -SizeBytes and every set needs -Path: a
  # disk_number create omits the size and refuses without a path.
  def test_a_source_disk_create_omits_the_size_and_requires_a_path
    orphan = Fog::Hyperv::Compute::Vhd.new(service: @service, disk_number: 3)
    assert_raises(ArgumentError) { orphan.create }
    assert_empty @service.calls

    vhd = Fog::Hyperv::Compute::Vhd.new(service: @service, vm: StubVm.new, disk_number: 3, path: 'C:\disks\src.vhdx')

    vhd.create

    assert_equal 3, last_call[:source_disk]
    refute last_call.key?(:size_bytes), 'the source-disk sets refuse -SizeBytes'
  end

  # The extension joins through create's public path: a :VHDSet disk is
  # named .vhds and an :Unknown format falls back to .vhdx — the Symbol
  # comparisons that used to make both impossible are gone.
  def test_the_format_extension_is_a_string_the_path_join_can_use
    vhdset = Fog::Hyperv::Compute::Vhd.new(
      service: @service, vm: StubVm.new, basename: 'disk', vhd_format: :VHDSet
    )
    vhdset.create

    assert vhdset.path.end_with?('disk.vhds'), "a :VHDSet disk is named .vhds (got #{vhdset.path})"

    unknown = Fog::Hyperv::Compute::Vhd.new(
      service: @service, vm: StubVm.new, basename: 'disk', vhd_format: :Unknown
    )
    unknown.create

    assert unknown.path.end_with?('disk.vhdx'), "an :Unknown format falls back to .vhdx (got #{unknown.path})"
  end
end
