# frozen_string_literal: true

require 'test_helper'
require_relative '../../support/recording_client'

require 'fog/hyperv/compute/requests/remove_item'

# Upstream's remove_item always sent force: true; the
# -LiteralPath rewrite dropped it, and no caller passes it, so the dropped
# default was never re-added. The consequence:
# the folder cleanup behind Server#destroy(true) recurses into the
# machine folder after Remove-VM has already succeeded, and one hidden or
# read-only item (a read-only parent .vhdx, a backup-agent flag) makes
# Remove-Item error — fog raises PSError with the VM gone and the folder
# left. -Force has no part in the wildcard question the rewrite was about.
class UnitRemoveItemForceTest < Minitest::Test
  def setup
    @client = TestSupport::RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
  end

  # The default: a plain call carries force — the parameter that survives
  # hidden and read-only items — alongside the literal path.
  def test_the_request_sends_force_by_default
    @client.remove_item(path: 'C:\VMs\web1\web1.vhdx', computer_name: 'NODE1')

    assert_equal 1, @client.cmd_calls.size

    _cmd, opts = @client.cmd_calls.first

    assert opts[:force], 'the request must send force by default'
    assert_equal 'C:\VMs\web1\web1.vhdx', opts[:literal_path]
  end

  # destroy(true)'s real call shape — recurse rides and force rides WITH it.
  def test_the_recursive_destroy_cleanup_sends_force_too
    @client.remove_item(path: 'C:\ClusterStorage\Volume1\web1', computer_name: 'NODE2', recurse: true)

    _cmd, opts = @client.cmd_calls.first

    assert opts[:force]
    assert opts[:recurse]
  end

  # force is not a caller dial: the folder cleanup behind destroy(true) dies
  # on a read-only item, and a splatted force:false re-opened that failure
  # AFTER Remove-VM had already succeeded. The fixed pair now rides last, so
  # the opt-in cannot be talked out of its own safety.
  def test_a_caller_cannot_turn_force_off
    @client.remove_item(path: 'C:\VMs\web1\web1.vhdx', force: false)

    _cmd, opts = @client.cmd_calls.first

    assert opts[:force], 'the request always removes behind read-only items'
  end

  # What PowerShell actually binds: the rendered optmap JSON carries
  # Force:true next to the literal path — the whole point is the wire shape.
  def test_the_rendered_call_binds_the_force_parameter
    @client.remove_item(path: 'C:\VMs\web1')

    _cmd, opts = @client.cmd_calls.first

    rendered = @client.send(:build_pscall, 'Remove-Item',
                            **opts.reject { |k, _| k.to_s.start_with?('_') },
                            _ps_version: 5).join("\n")

    assert_includes rendered.upcase, '"FORCE":TRUE'
    assert_includes rendered.upcase, '"LITERALPATH"'
  end

  # The gate did not move: an invalid path still refuses before any wire
  # traffic, force default or not.
  def test_a_glob_path_is_still_refused_before_the_force_default_matters
    assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) do
      @client.remove_item(path: 'C:\VMs\*')
    end

    assert_empty @client.cmd_calls
  end
end
