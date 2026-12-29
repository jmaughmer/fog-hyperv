# frozen_string_literal: true

require 'test_helper'
require_relative '../../support/recording_client'

class UnitVhdResizeTest < Minitest::Test
  PATH = 'C:\VMs\web1\disk.vhdx'

  def setup
    @client = TestSupport::RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
    @vhd = Fog::Hyperv::Compute::Vhd.new(service: @client, computer_name: 'node1', disk_identifier: 'disk-1',
                                         path: PATH, size: 1024)
  end

  def test_a_changed_size_resizes_the_disk_on_its_node
    @vhd.size = 2048
    @vhd.save

    assert_equal [['Resize-VHD', { _target_computer: 'node1', _skip_json: true, path: PATH, size_bytes: 2048 }]],
                 @client.cmd_calls
  end

  def test_an_unchanged_size_sends_nothing
    @vhd.save

    assert_empty @client.cmd_calls
  end
end
