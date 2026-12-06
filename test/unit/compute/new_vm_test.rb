# frozen_string_literal: true

require 'test_helper'

require_relative '../../support/recording_client'

require 'fog/hyperv/compute/requests/new_vm'

# New-VM's New VHD parameter set makes -NewVHDPath and -NewVHDSizeBytes
# mutually mandatory. The client-side guard named a misspelled key
# (new_whd_path), so it fired when SIZE was present but PATH was missing —
# the inverse of the case it exists for — and a path WITHOUT size passed the
# guard and failed host-side.
class UnitNewVmTest < Minitest::Test
  def setup
    @client = TestSupport::RecordingClient.new(
      hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
      hyperv_username: 'test',
      hyperv_password: 'test'
    )
  end

  def test_a_new_vhd_path_without_size_is_refused_before_the_wire
    error = assert_raises(ArgumentError) do
      @client.new_vm(name: 'vm1', new_vhd_path: 'C:\\VMs\\vm1\\vm1.vhdx')
    end

    assert_includes error.message, 'new_vhd_size_bytes'
    assert_empty @client.recorded_shells, 'the refusal precedes the wire'
  end

  def test_a_new_vhd_size_without_path_is_refused_too
    error = assert_raises(ArgumentError) do
      @client.new_vm(name: 'vm1', new_vhd_size_bytes: 536_870_912)
    end

    assert_includes error.message, 'new_vhd_path'
    assert_empty @client.recorded_shells
  end

  def test_a_create_that_names_neither_guard_key_rides
    @client.new_vm(name: 'vm1')

    assert_equal 1, @client.recorded_shells.size
  end

  def test_both_guard_keys_ride_together
    @client.new_vm(name: 'vm1', new_vhd_path: 'C:\\VMs\\vm1\\vm1.vhdx', new_vhd_size_bytes: 536_870_912)

    assert_equal 1, @client.recorded_shells.size
  end
end
