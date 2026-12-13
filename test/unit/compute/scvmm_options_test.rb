# frozen_string_literal: true

require 'test_helper'
require 'fog/hyperv/compute/requests/get_scvmm_fabric'
require 'fog/hyperv/compute/requests/get_scvmm_server_info'
require_relative '../../support/recording_client'

# The mode as a CLIENT property: the three options parse identically on Real
# and Mock, blank names the direct mode (the existing suite is the regression
# gate for that default), and both capability probes branch on the mode —
# valid? through the server-info read, supports_clusters? through the fabric
# read's cluster section under the EXACT tri-state contract (a transient
# failure answers nil unmemorized). Direct-mode paths ride untouched.
class UnitScvmmOptionsTest < Minitest::Test
  BASE = {
    hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
    hyperv_username: 'test', hyperv_password: 'test'
  }.freeze

  class FaultClient < TestSupport::RecordingClient
    attr_accessor :fault

    # Records before raising: a faulted probe is still a probe the wire saw,
    # and the tri-state tests count exactly that.
    def run_cmd(cmd, **options)
      @recorded_shells << [:run_cmd, cmd, options]
      raise @fault if @fault

      options[:_skip_json] ? @exec_answer : @answer
    end
  end

  def client(**overrides)
    FaultClient.new(**BASE, **overrides)
  end

  def output(json)
    Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(json, '', 0)
  end

  # --- the option surface: blank defaults, validated values ------------------

  def test_a_client_without_options_is_direct
    plain = client

    refute_predicate plain, :scvmm?
    assert_equal :direct, plain.hyperv_management_mode
    assert_equal 'localhost', plain.hyperv_scvmm_server
    assert_equal 8100, plain.hyperv_scvmm_port
  end

  def test_a_blank_mode_or_server_or_port_falls_to_the_defaults
    defaulted = client(hyperv_management_mode: '', hyperv_scvmm_server: '', hyperv_scvmm_port: '')

    refute_predicate defaulted, :scvmm?
    assert_equal 'localhost', defaulted.hyperv_scvmm_server
    assert_equal 8100, defaulted.hyperv_scvmm_port
  end

  def test_the_scvmm_mode_and_its_server_and_port_ride_the_client
    managed = client(hyperv_management_mode: 'scvmm',
                     hyperv_scvmm_server: 'scvmm.example.com',
                     hyperv_scvmm_port: '8101')

    assert_predicate managed, :scvmm?
    assert_equal :scvmm, managed.hyperv_management_mode
    assert_equal 'scvmm.example.com', managed.hyperv_scvmm_server
    assert_equal 8101, managed.hyperv_scvmm_port
  end

  def test_an_invalid_mode_or_port_raises_on_construction_naming_the_option
    error = assert_raises(ArgumentError) { client(hyperv_management_mode: :hybrid) }
    assert_includes error.message, 'hyperv_management_mode'

    error = assert_raises(ArgumentError) { client(hyperv_scvmm_port: 70_000) }
    assert_includes error.message, 'hyperv_scvmm_port'

    error = assert_raises(Fog::Hyperv::Errors::InvalidHostInput) do
      client(hyperv_scvmm_server: 'not a host')
    end
    assert_includes error.message, 'hyperv_scvmm_server'
  end

  def test_the_mock_answers_the_predicate_from_the_same_option_parsing
    Fog.mock!
    mock = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')
    managed = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test',
                               hyperv_management_mode: 'scvmm')

    refute_predicate mock, :scvmm?
    assert_predicate managed, :scvmm?
    assert_raises(ArgumentError) do
      Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test', hyperv_management_mode: :hybrid)
    end
  ensure
    Fog.unmock!
  end

  # --- valid?: the SCVMM probe is the server-info read ------------------------

  def test_the_direct_validity_probe_never_touches_the_vmm_module
    plain = client

    refute_predicate plain, :valid? # the recording wire answers no names, so no validity
    assert_empty plain.recorded_shells, 'the direct probe rides WQL, not a script'
    assert_equal 1, plain.recorded_wql.size
    assert_includes plain.recorded_wql.first[0], 'Msvm_ComputerSystem'
  end

  def test_the_scvmm_validity_probe_asks_the_server_info_read
    managed = client(hyperv_management_mode: :scvmm)
    managed.exec_answer = output('{"Name": "scvmm.example.com", "ProductVersion": "10.25.0.0"}')

    assert_predicate managed, :valid?
    assert_equal 1, managed.recorded_shells.size
    assert_includes managed.recorded_shells.first[1], 'Get-SCVMMServer'
  end

  def test_the_scvmm_validity_probe_answers_false_on_a_failed_read
    managed = client(hyperv_management_mode: :scvmm)
    managed.fault = RuntimeError.new('the link dropped')

    refute_predicate managed, :valid?
  end

  # --- supports_clusters?: the exact tri-state on the SCVMM probe -------------

  def test_the_scvmm_cluster_probe_answers_and_memoizes_a_confident_yes
    managed = cluster_probe_client('{"clusters": [{"name": "hv-cluster.example.com"}]}')

    assert_same true, managed.supports_clusters?
    assert_same true, managed.supports_clusters?
    assert_equal 1, managed.recorded_shells.size, 'the memo is not a second round trip'
    assert_includes managed.recorded_shells.first[1], 'Get-SCVMHostCluster'
    refute_includes managed.recorded_shells.first[1], "$fogSections['hosts']",
                    'the probe reads ONLY the cluster section'
  end

  def test_an_answered_empty_cluster_list_is_a_confident_no_that_rides_the_memo
    managed = cluster_probe_client('{"clusters": []}')

    assert_same false, managed.supports_clusters?
    assert_same false, managed.supports_clusters?
    assert_equal 1, managed.recorded_shells.size
  end

  def test_a_transport_failure_answers_nil_and_is_asked_again_instead_of_memoized
    managed = cluster_probe_client(nil)
    managed.fault = RuntimeError.new('the module import timed out')

    assert_nil managed.supports_clusters?, 'a flap is indeterminate, not a no'
    managed.fault = nil
    managed.exec_answer = output('{"clusters": [{"name": "hv-cluster.example.com"}]}')

    assert_same true, managed.supports_clusters?, 'the link cleared, so the re-ask answers'
    assert_equal 2, managed.recorded_shells.size, 'the transport failure earned no memo'
  end

  def test_a_machine_worded_refusal_never_memoizes_in_scvmm_mode
    managed = cluster_probe_client(nil)
    managed.fault = Fog::Hyperv::Errors::PSError.new(
      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('', 'the VMM server was not found', 1), 'probe'
    )

    assert_nil managed.supports_clusters?
    assert_nil managed.supports_clusters?
    assert_equal 2, managed.recorded_shells.size,
                 'a failed fabric read says nothing about the cluster — the nil re-asks (B4.10(d))'
  end

  def test_the_direct_cluster_probe_rides_wql_not_the_vmm_module
    plain = client

    refute_predicate plain, :scvmm?
    assert_same false, plain.supports_clusters? # the recording WQL answers no names
    assert_equal 1, plain.recorded_wql.size
    assert_equal 'root/mscluster', plain.recorded_wql.first[1][:_namespace]
    assert_empty plain.recorded_shells
  end

  private

  def cluster_probe_client(json)
    managed = client(hyperv_management_mode: :scvmm)
    managed.fault = nil
    managed.exec_answer = output(json) if json
    managed
  end
end
