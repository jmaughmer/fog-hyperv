# frozen_string_literal: true

require 'test_helper'

# The warm-session reuse gate: the plugin's ClientPool checks a client
# out only when #reusable? says its shell is idle, untainted, and open. The
# flag trio rides the call guard — an in-flight call is never idle, an error
# that escapes taints the shell until a clean call proves it well, and a
# closed client never reuses.
class UnitWinrmShellReuseTest < Minitest::Test
  # A shell that records what the client answered mid-run: the in-flight
  # probe reads reusable? while the call still holds the guard.
  class InFlightShell
    attr_reader :seen_reusable

    def initialize(client)
      @client = client
      @seen_reusable = []
    end

    def run(_script)
      @seen_reusable << @client.reusable?
      'OK'
    end
  end

  # One transport failure, then clean: the retry leg of the taint rule.
  class FlakyShell
    attr_reader :runs

    def initialize(failures:)
      @failures = failures
      @runs = 0
    end

    def run(_script)
      @runs += 1
      raise Errno::ECONNRESET if @runs <= @failures

      'OK'
    end
  end

  class FakeConn
    def initialize(shell)
      @shell = shell
    end

    def shell(_type)
      @shell
    end

    def replace(shell)
      @shell = shell
    end
  end

  class GuardClient < Fog::Hyperv::Compute::Real
    def connect(_endpoint = nil)
      nil
    end
  end

  def build_client
    GuardClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman',
                    hyperv_username: 'test', hyperv_password: 'test')
  end

  def test_a_fresh_client_is_reusable
    assert_predicate build_client, :reusable?, 'a never-dialed client has no shell to taint'
  end

  def test_a_call_in_flight_is_not_idle
    client = build_client
    shell = InFlightShell.new(client)

    answer = client.send(:with_reusable_shell, FakeConn.new(shell)) { |run| run.call('x') }

    assert_equal 'OK', answer
    assert_equal [false], shell.seen_reusable,
                 'the guard must answer not-idle WHILE the call runs — the pool checks mid-call'
    assert_predicate client, :reusable?, 'a clean call leaves the client reusable again'
  end

  def test_an_unrecovered_error_taints_until_a_clean_call
    client = build_client
    conn = FakeConn.new(FlakyShell.new(failures: 100))

    assert_raises(Errno::ECONNRESET) do
      client.send(:with_reusable_shell, conn, retryable: true) { |run| run.call('x') }
    end
    refute_predicate client, :reusable?, 'the error that escaped taints the shell for the pool'

    fresh = FlakyShell.new(failures: 0)
    conn.replace(fresh)

    assert_equal 'OK', client.send(:with_reusable_shell, conn, retryable: true) { |run| run.call('x') }
    assert_predicate client, :reusable?, 'a clean call on a live shell proves it well again'
  end

  def test_a_recovered_retry_does_not_taint
    client = build_client
    conn = FakeConn.new(FlakyShell.new(failures: 1))

    answer = client.send(:with_reusable_shell, conn, retryable: true) { |run| run.call('x') }

    assert_equal 'OK', answer
    assert_predicate client, :reusable?, 'the retry recovered the call — the shell is sound'
  end

  def test_a_closed_client_never_reuses
    client = build_client
    client.close

    refute_predicate client, :reusable?, 'a closed client holds no live shell'
  end

  def test_the_mock_answers_the_gate_without_a_transport
    Fog.mock!
    mock = Fog::Compute.new(provider: 'hyperv', hyperv_username: 'test')

    assert_predicate mock, :reusable?, 'a mock has no shell to taint'
    mock.close

    refute_predicate mock, :reusable?, 'a closed mock answers the closed gate'
  ensure
    Fog.unmock!
  end
end
