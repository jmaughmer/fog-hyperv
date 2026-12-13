# frozen_string_literal: true

require 'test_helper'

# The transport's edge shapes: a WQL transport that answers no xml_fragment
# answered NoMethodError where the callers document an empty answer, an empty
# command list sent an empty string over a live shell (and with
# separate_calls: true raised on nil output), and several targets answered
# with only the LAST target's output, decoded once.
class UnitWinrmEdgeGuardsTest < Minitest::Test
  class GuardClient < Fog::Hyperv::Compute::Real
    def connect(_endpoint = nil)
      nil
    end
  end

  def client
    @client ||= GuardClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
                                hyperv_username: 'test', hyperv_password: 'test')
  end

  # --- run_wql: a missing xml_fragment answers nil, not a crash ---------------

  def test_a_wql_transport_without_an_xml_fragment_answers_nil
    transport = Object.new
    transport.define_singleton_method(:run_wql) { |_query, _fragment| { xml_fragment: nil } }
    client.instance_variable_set(:@connection, transport)

    assert_nil client.send(:run_wql, 'SELECT Name FROM Whatever')
  end

  def test_a_wql_transport_that_answers_nothing_at_all_answers_nil
    transport = Object.new
    transport.define_singleton_method(:run_wql) { |_query, _fragment| nil }
    client.instance_variable_set(:@connection, transport)

    assert_nil client.send(:run_wql, 'SELECT Name FROM Whatever')
  end

  # --- run_cmdlist: the empty list and the multi-target list are refused ------

  def test_an_empty_command_list_is_refused_before_any_dial
    error = assert_raises(ArgumentError) { client.send(:run_cmdlist, []) }

    assert_includes error.message, 'at least one command'
  end

  def test_several_targets_are_refused_rather_than_answered_by_the_last_one
    error = assert_raises(ArgumentError) do
      client.send(:run_cmdlist, [['Get-VM', {}]], target_computer: %w[node-a node-b])
    end

    assert_includes error.message, 'one machine'
    assert_includes error.message, '2'
  end

  # --- valid?: a Boolean, never nil --------------------------------------------

  # rubocop:disable Minitest/AssertTruthy, Minitest/RefuteFalse -- the pin is the EXACT
  # boolean: nil is the pre-fix answer, and refute/assert would both pass on it.
  def test_valid_answers_a_boolean_for_every_wql_answer
    client.define_singleton_method(:run_wql) { |_query, **_opts| { name: 'HV01' } }

    assert_equal true, client.valid?

    client.define_singleton_method(:run_wql) { |_query, **_opts| {} }

    assert_equal false, client.valid?, 'a hash without a name is an empty answer, not nil'

    client.define_singleton_method(:run_wql) { |_query, **_opts| nil }

    assert_equal false, client.valid?, 'a nil answer is an empty answer'
  end

  # --- supports_clusters?: a nil answer is the documented confident no ---------

  def test_a_nil_wql_answer_memoises_a_confident_no
    client.define_singleton_method(:run_wql) { |_query, **_opts| nil }

    assert_equal false, client.supports_clusters?, 'an empty answer is a confident no, per the tri-state'
    assert_equal false, client.supports_clusters?, 'and it is memoised: the second call asks nothing'
  end

  # --- cluster node discovery: a one-node cluster answers a bare Hash ----------

  # Get-ClusterNode on a single-node cluster answers ONE bare object, and
  # Array() on a Hash produces key/value PAIRS, never rows — the shared row
  # wrapper is the one wrap: array stays, anything else wraps unless empty.
  def test_a_one_node_cluster_answers_its_single_node
    client.define_singleton_method(:run_cmd) { |_cmd, **_opts| { name: 'NODE1' } }

    assert_equal ['node1'], client.send(:discover_cluster_node_names)
  end

  def test_a_cluster_node_read_that_answers_nothing_wraps_to_no_nodes
    client.define_singleton_method(:run_cmd) { |_cmd, **_opts| nil }

    assert_equal [], client.send(:discover_cluster_node_names)
  end
  # rubocop:enable Minitest/AssertTruthy, Minitest/RefuteFalse
end
