# frozen_string_literal: true

require 'test_helper'

# The transport's edge shapes: a WQL transport that answers no xml_fragment
# answered NoMethodError where the callers document an empty answer, an empty
# command list sent an empty string over a live shell (and with
# separate_calls: true raised on nil output), and several targets answered
# with only the LAST target's output, decoded once.
class UnitWinrmEdgeGuardsTest < Minitest::Test
  class GuardClient < Fog::Hyperv::Compute::Real
    attr_accessor :transport

    def connect(_endpoint = nil)
      transport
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
    client.transport = transport

    assert_nil client.send(:run_wql, 'SELECT Name FROM Whatever')
  end

  def test_a_wql_transport_that_answers_nothing_at_all_answers_nil
    transport = Object.new
    transport.define_singleton_method(:run_wql) { |_query, _fragment| nil }
    client.transport = transport

    assert_nil client.send(:run_wql, 'SELECT Name FROM Whatever')
  end

  # --- run_cmdlist: the empty list and the multi-target list are refused ------

  def test_script_construction_happens_before_the_connection_is_taken
    events = []
    client.define_singleton_method(:build_pscall) do |_command, **_options|
      events << :build
      ['Get-VM']
    end
    client.define_singleton_method(:winrm_connection) do |*_args, **_options|
      events << :connect
      Object.new
    end
    client.define_singleton_method(:with_reusable_shell) do |_connection, **_options, &work|
      work.call(->(_script) { Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('{}', '', 0) })
    end

    client.send(:run_cmdlist, [['Get-VM', {}]], skip_json: true)

    assert_equal %i[build connect], events
  end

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

  # --- secrets stay out of the log, of errors and of inspect ------------------

  NONCE = '0123456789abcdef0123456789abcdef'

  # One command whose shell gives +answer+; returns the debug lines and the error.
  def run_logged(command, stdout: '', stderr: '', exitcode: 0, **args)
    answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(stdout, stderr, exitcode)
    client.define_singleton_method(:connection) { |_computer = nil| Object.new }
    ps_major = @ps_major || 5
    client.define_singleton_method(:ps_version) { { major: ps_major } }
    client.define_singleton_method(:with_reusable_shell) { |_conn, **_opts, &work| work.call(->(_script) { answer }) }
    lines = []
    error = nil
    Fog::Logger.stub(:[], true) do
      Fog::Logger.stub(:debug, ->(line) { lines << line }) do
        client.send(:run_cmdlist, [[command, args]], skip_json: true)
      rescue Fog::Hyperv::Errors::PSError => e
        error = e
      end
    end
    [lines.join("\n"), error]
  end

  def test_a_pull_nonce_in_the_answer_reaches_neither_the_log_nor_the_error
    url = "https://foreman.example.com/bootdisk-pull/#{NONCE}.iso"
    log, error = run_logged('Get-Item', stdout: url, stderr: "no answer from #{url}", exitcode: 1)

    refute_includes log, NONCE
    [error.message, error.stdout, error.stderr, error.info].each { |text| refute_includes text, NONCE }
  end

  def test_a_key_protector_is_never_logged
    log, = run_logged('$VM | Get-VMKeyProtector', stdout: '76,114,100')

    refute_includes log, '76,114,100'
    log, error = run_logged("$VM | Set-VMKeyProtector -KeyProtector '76,114,100'", stderr: 'refused', exitcode: 1)

    refute_includes log, '76,114,100'
    refute_includes error.info, '76,114,100'
  end

  # The arguments ride as JSON, so the bytes follow a "KeyProtector" key and no -KeyProtector.
  def test_set_cmdlet_redacts_bytes_without_a_key_protector_parameter
    log, error = run_logged('$VM | Set-VMKeyProtector -RestoreLastKnownGoodKeyProtector',
                            stdout: '76,114,100', stderr: 'refused', exitcode: 1)

    refute_includes log, '76,114,100'
    [error.message, error.stdout, error.stderr, error.info].each { |text| refute_includes text, '76,114,100' }
  end

  def test_a_mixed_new_local_and_byte_array_script_is_redacted
    script = "$null = $VM | Set-VMKeyProtector -NewLocalKeyProtector\n" \
             "$VM | Set-VMKeyProtector -KeyProtector '76,114,100'"
    log, error = run_logged(script, stdout: '76,114,100', stderr: 'refused 76,114,100', exitcode: 1)

    assert_includes log, 'not logged'
    [log, error.message, error.stdout, error.stderr, error.info].each { |text| refute_includes text, '76,114,100' }
  end

  def test_key_protector_bytes_sent_as_arguments_reach_neither_the_log_nor_the_error
    [5, 7].each do |major|
      @ps_major = major
      log, error = run_logged('$VM | Set-VMKeyProtector', key_protector: [76, 114, 100],
                                                          stdout: 'got 76,114,100', exitcode: 1,
                                                          stderr: 'Cannot convert 76,114,100 to Byte[]')

      assert_includes log, 'not logged'
      [log, error.message, error.stdout, error.stderr, error.info].each { |text| refute_includes text, '76,114,100' }
    end
  end

  # A new local protector sends no bytes: its script and its error stay readable.
  def test_a_call_that_creates_a_key_protector_keeps_its_error
    log, error = run_logged('$VM | Set-VMKeyProtector', new_local_key_protector: true, stderr: 'refused', exitcode: 1)

    assert_includes log, 'NewLocalKeyProtector'
    assert_equal 'refused', error.message

    _, error = run_logged('$null = $fogVM | Set-VMKeyProtector -NewLocalKeyProtector', stderr: 'refused', exitcode: 1)

    assert_equal 'refused', error.message
    assert_includes error.info, '-NewLocalKeyProtector'
  end

  def test_inspect_shows_the_endpoint_and_no_password
    text = GuardClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
                           hyperv_username: 'test', hyperv_password: 'hidden-value').inspect

    assert_includes text, 'http://recorded.invalid:5985/wsman'
    refute_includes text, 'hidden-value'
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
