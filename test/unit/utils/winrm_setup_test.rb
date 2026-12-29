# frozen_string_literal: true

require 'test_helper'
require 'timeout'

class UnitWinrmSetupTest < Minitest::Test
  # Fog::Hyperv::Compute::Real opens a WinRM connection on initialize, and what is
  # under test here is only the script it sends down once it has one
  class OfflineClient < Fog::Hyperv::Compute::Real
    def connect(_endpoint = nil)
      nil
    end
  end

  # Records what the shell was asked to run, and answers the way a shell that
  # agrees with everything does
  class RecordingShell
    attr_reader :calls

    def initialize
      @calls = []
    end

    def run(cmd)
      @calls << cmd
      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('{}', '', 0)
    end
  end

  class RecordingConnection
    def initialize(shell)
      @shell = shell
    end

    # The connection hands out ONE shell object and the client keeps it
    # open between calls; the block-less shape is the real ruby-winrm API.
    def shell(_session)
      @shell
    end
  end

  def setup
    shell = @shell = RecordingShell.new
    @client = OfflineClient.new(
      hyperv_endpoint: 'http://hyperv.example:5985/wsman',
      hyperv_username: 'test',
      hyperv_password: 'test'
    )
    # The block runs on the client, so the recorder has to be captured here rather
    # than read off an instance variable of the test
    # One connection object per client: the client keeps its runspace per
    # connection, so a connection() that built a fresh object per call would
    # never exercise (or bound) the reuse.
    @client.define_singleton_method(:connection) { |_computer| @connection ||= RecordingConnection.new(shell) }
    @client.run_cmd('Get-VM', _skip_json: true)
    # The run that carried the command; the PowerShell version probe may have run
    # first, and it is not what these checks are about
    @script = @shell.calls.find { |call| call.include?('Get-VM') }
  end

  def test_public_run_cmd_honors_a_late_shell_opener_override
    client = build_offline_client
    shell = RecordingShell.new
    connection = Object.new
    connection.define_singleton_method(:shell) { |_session| raise 'captured opener bypassed late fake' }
    client.define_singleton_method(:connection) { |_computer| connection }
    client.define_singleton_method(:open_reusable_shell) { |_conn| shell }

    client.run_cmd('Get-VM', _skip_json: true, _ps_version: 5)

    assert_equal 1, shell.calls.size
    assert_includes shell.calls.last, 'Get-VM'
  end

  def test_public_request_close_honors_a_late_subclass_callback
    client_class = Class.new(OfflineClient)
    client = client_class.new(
      hyperv_endpoint: 'http://hyperv.example:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test'
    )
    shell = ScriptedShell.new
    connection = RecordingConnection.new(shell)
    client.define_singleton_method(:connection) { |_computer| connection }
    client.run_cmd('Get-VM', _skip_json: true, _ps_version: 5)
    close_calls = []
    client_class.define_method(:close_long_operation_connections) { close_calls << :close }

    client.close

    assert_equal [:close], close_calls
  end

  # A progress bar renders into the response over a shell, and the control
  # characters in the rendering make the reply impossible to parse, which arrives
  # as a transport error that says nothing about the call that caused it
  def test_progress_rendering_is_turned_off_before_anything_is_asked
    assert_includes @shell.calls.first, "$ProgressPreference = 'SilentlyContinue'"
  end

  def test_the_shell_still_asks_no_questions_and_stops_at_the_first_error
    assert_includes @shell.calls.first, "$ConfirmPreference = 'None'"
    assert_includes @shell.calls.first, "$ErrorActionPreference = 'Stop'"
  end

  # The settings are session state, and the runspace is now session-long: a
  # fresh runspace gets them prepended to its OPENING script — one run, not a
  # dedicated call — and the reused shell keeps them for every later call, so
  # they are never re-sent on that runspace. A runspace that is reopened (lost
  # or closed) starts a fresh session and so carries them again.
  def test_the_settings_ride_the_first_script_once_per_runspace
    first = ScriptedShell.new
    conn = QueueConnection.new([first, ScriptedShell.new])

    @client.with_reusable_shell(conn) { |run| run.call('Get-VM') }

    assert_equal 1, first.calls.size, 'one run carries the settings and the command together'
    assert first.calls.first.start_with?(Fog::Hyperv::Utils::WinrmExecution::SHELL_SETTINGS),
           'the opening script begins with the session settings'
    assert_includes first.calls.first, 'Get-VM'

    # A second command rides the same runspace: no re-issued settings.
    @client.with_reusable_shell(conn) { |run| run.call('Stop-VM') }

    assert_equal 2, first.calls.size, 'the reused runspace adds the command only'
    assert_equal 'Stop-VM', first.calls.last, 'a reused runspace is not configured twice'

    # Closing hands the runspace back; the next call opens a fresh one, which
    # must carry the settings again.
    @client.close
    reopened = ScriptedShell.new
    @client.define_singleton_method(:connection) { |_computer| QueueConnection.new([reopened]) }
    @client.with_reusable_shell(QueueConnection.new([reopened])) { |run| run.call('Get-VM') }

    assert reopened.calls.first.start_with?(Fog::Hyperv::Utils::WinrmExecution::SHELL_SETTINGS),
           'a fresh runspace gets the settings prefixed again'
  end

  def test_nested_guards_share_one_runspace_without_recursive_locking
    shell = RecordingShell.new
    connection = RecordingConnection.new(shell)
    client = OfflineClient.new(
      hyperv_endpoint: 'http://hyperv.example:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test'
    )

    client.with_reusable_shell(connection) do
      client.with_reusable_shell(connection) { |run| run.call('Get-VM') }
      client.with_reusable_shell(connection) { |run| run.call('Stop-VM') }
    end

    assert_equal 2, shell.calls.size
    assert_includes shell.calls.first, 'Get-VM'
    assert_includes shell.calls.last, 'Stop-VM'
  end

  def test_an_outer_retryable_guard_does_not_replay_an_inner_unretryable_mutation
    shell = ScriptedShell.new([Errno::ECONNRESET])
    connection = RecordingConnection.new(shell)
    client = OfflineClient.new(
      hyperv_endpoint: 'http://hyperv.example:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test'
    )

    assert_raises(Errno::ECONNRESET) do
      client.with_reusable_shell(connection, retryable: true) do
        client.with_reusable_shell(connection, retryable: false) { |run| run.call('mutation') }
      end
    end

    assert_equal 1, shell.calls.size, 'the inner mutation was attempted once, not replayed by the outer guard'
  end

  def test_an_outer_guard_does_not_replay_a_nested_mutation_on_another_connection
    outer_shell = ScriptedShell.new([Errno::ECONNRESET])
    inner_shell = ScriptedShell.new
    outer_connection = RecordingConnection.new(outer_shell)
    inner_connection = RecordingConnection.new(inner_shell)
    client = OfflineClient.new(
      hyperv_endpoint: 'http://hyperv.example:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test'
    )
    mutations = 0

    assert_raises(Errno::ECONNRESET) do
      client.with_reusable_shell(outer_connection, retryable: true) do |outer_run|
        client.with_reusable_shell(inner_connection, retryable: false) { |run| run.call('mutation') }
        mutations += 1
        outer_run.call('outer')
      end
    end

    assert_equal 1, mutations
    assert_equal 1, inner_shell.calls.size
  end

  def test_nested_guards_keep_the_outer_call_in_flight
    shell = RecordingShell.new
    connection = RecordingConnection.new(shell)
    client = OfflineClient.new(
      hyperv_endpoint: 'http://hyperv.example:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test'
    )

    client.with_reusable_shell(connection) do
      client.with_reusable_shell(connection) { |_run| nil }

      refute_predicate client, :reusable?, 'the inner guard must not clear the outer call’s in-flight state'
    end

    assert_predicate client, :reusable?, 'the outer guard clears the state when it returns'
  end

  def test_in_flight_state_last_through_shell_close
    shell = BlockingCloseShell.new([:settings])
    connection = RecordingConnection.new(shell)
    client = OfflineClient.new(
      hyperv_endpoint: 'http://hyperv.example:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test'
    )
    client.with_reusable_shell(connection) { |run| run.call('prime') }
    shell.queue(Errno::ECONNRESET)
    error = nil
    thread = Thread.new do
      client.with_reusable_shell(connection, retryable: false) { |run| run.call('mutation') }
    rescue Errno::ECONNRESET => e
      error = e
    end

    shell.close_started.pop

    refute_predicate client, :reusable?, 'the guard remains in flight while the lost shell closes'
    shell.release_close << true
    thread.join(5)

    assert_instance_of Errno::ECONNRESET, error
    refute_predicate thread, :alive?
  end

  def test_a_waiting_guard_does_not_use_stale_nested_state
    shell = ScriptedShell.new([:ok, Errno::ECONNRESET, :ok, :ok])
    connection = RecordingConnection.new(shell)
    client = build_offline_client
    a_inside = Queue.new
    a_release = Queue.new
    thread_a = Thread.new do
      client.with_reusable_shell(connection) do
        a_inside << true
        a_release.pop
      end
    end
    a_inside.pop

    refute_predicate client, :reusable?, 'the first guard is still in flight'

    b_started = Queue.new
    mutations = 0
    error = nil
    thread_b = Thread.new do
      b_started << true
      client.with_reusable_shell(connection, retryable: true) do |outer_run|
        client.with_reusable_shell(connection, retryable: false) { |run| run.call('mutation') }
        mutations += 1
        outer_run.call('outer')
      end
    rescue Errno::ECONNRESET => e
      error = e
    end
    Timeout.timeout(5) { b_started.pop }

    assert_nil thread_b.join(0.25), 'the second guard waits while the first holds the connection'
    a_release << true
    thread_a.join(5)
    thread_b.join(5)

    assert_instance_of Errno::ECONNRESET, error
    assert_equal 1, mutations
    assert_equal 2, shell.calls.size
    refute_predicate client, :reusable?, 'the escaping transport error is still visible'
  ensure
    a_release << true if a_release
    thread_a&.join(5)
    thread_b&.join(5)
  end

  # A recovered inner error is absorbed by the inner guard and does not poison
  # the outer frame. The inner failure happens while opening a runspace and its
  # block performs no run, isolating nested_error from nested_activity.
  def test_an_inner_guard_retry_does_not_poison_the_outer_frame_or_client
    outer_shell = ScriptedShell.new
    replay_shell = ScriptedShell.new
    outer_conn = QueueConnection.new([outer_shell, replay_shell])
    inner_conn = RecoveringOpenConnection.new(ScriptedShell.new)
    client = build_offline_client

    client.with_reusable_shell(outer_conn, retryable: true) do |outer_run|
      client.with_reusable_shell(inner_conn, retryable: true) { |_run| nil }

      # The inner guard recovered without running a statement, so the outer
      # frame still has its own pre-run retry available.
      outer_shell.queue(Errno::ECONNRESET)
      outer_run.call('outer')
    end

    assert_equal 2, outer_conn.handed_out.size
    assert_predicate outer_shell, :closed?
    assert_equal 2, inner_conn.opens
    assert_equal 1, replay_shell.calls.size
    assert_includes replay_shell.calls.last, 'outer'
    assert_predicate client, :reusable?
  end

  # ------------------------------------------------ the reopen-and-replay guard
  #
  # A runspace the WinRM service forgot answers the next command with a lost
  # shell (WS-Man fault 2150858843, a reset socket, a transport error). The
  # guard reopens the shell and replays the call ONCE — but only while no
  # statement has executed, so no side effect runs twice. The run counter
  # used to increment BEFORE shell.run, so a shell lost on its very first
  # run already counted one completed statement and the replay never fired:
  # the whole recovery was dead code.

  # Stands in for the fake-gem fault whose class name the guard matches on.
  module FakeWinRM
    class WinRMWSManFault < StandardError
      def code
        2_150_858_843
      end
    end
  end

  # A runspace that answers its queued outcomes in order (anything but an
  # exception is a good run) and records the close it was owed.
  class ScriptedShell
    attr_reader :calls

    def initialize(outcomes = [])
      @outcomes = outcomes
      @calls = []
      @closed = false
    end

    def queue(outcome)
      @outcomes << outcome
    end

    def run(cmd)
      @calls << cmd
      outcome = @outcomes.shift
      raise outcome if outcome.is_a?(Exception) || (outcome.is_a?(Class) && outcome <= Exception)
      return outcome if outcome.is_a?(Fog::Hyperv::Utils::Winrm::LocalExecOutput)

      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('{}', '', 0)
    end

    def close
      @closed = true
    end

    def closed?
      @closed
    end
  end

  class BlockingCloseShell < ScriptedShell
    attr_reader :close_started, :release_close

    def initialize(outcomes = [])
      super
      @close_started = Queue.new
      @release_close = Queue.new
    end

    def close
      @close_started << true
      @release_close.pop
      super
    end
  end

  # Hands out its queued shells one per open, recording how many were taken.
  class QueueConnection
    attr_reader :handed_out

    def initialize(shells)
      @shells = shells
      @handed_out = []
    end

    def shell(_session)
      shell = @shells.shift
      raise 'no scripted shell left' unless shell

      @handed_out << shell
      shell
    end
  end

  # Loses the first shell opening, then answers like a healthy connection.
  class RecoveringOpenConnection
    attr_reader :opens

    def initialize(shell)
      @shell = shell
      @opens = 0
    end

    def shell(_session)
      @opens += 1
      raise Errno::ECONNRESET if @opens == 1

      @shell
    end
  end

  def test_a_shell_lost_on_the_first_run_is_reopened_and_the_call_replays
    dead = ScriptedShell.new([:settings])
    fresh = ScriptedShell.new
    conn = QueueConnection.new([dead, fresh])

    # Prime the cache: the first call opens dead, uses it once, and keeps it.
    @client.with_reusable_shell(conn) { |run| run.call('Get-VM') }
    # The service forgot the runspace before the next call's first command.
    dead.queue(Errno::ECONNRESET)

    out = @client.with_reusable_shell(conn) { |run| run.call('Stop-VM') }

    assert_equal '{}', out.stdout, 'the replayed call answered normally'
    assert_predicate dead, :closed?, 'the lost runspace is handed back before the reopen'
    assert_equal 2, conn.handed_out.size, 'exactly one reopen'
    assert_equal 1, fresh.calls.size, 'the reopened runspace carries its settings and the replay in one opening run'
    assert_includes fresh.calls.last, 'Stop-VM'
    # rubocop:enable Minitest/MultipleAssertions
  end

  def test_the_wsman_shell_not_found_fault_licenses_the_same_replay
    dead = ScriptedShell.new([:settings])
    fresh = ScriptedShell.new
    conn = QueueConnection.new([dead, fresh])
    @client.with_reusable_shell(conn) { |run| run.call('Get-VM') }
    dead.queue(FakeWinRM::WinRMWSManFault.new('The WS-Management service cannot find the shell (2150858843)'))

    out = @client.with_reusable_shell(conn) { |run| run.call('Stop-VM') }

    assert_equal '{}', out.stdout
    assert_predicate dead, :closed?
  end

  # The other side of the once-only rule: the first statement COMPLETED, so
  # its side effect happened, and a shell lost at the second statement is the
  # machine's answer, not a pause. Nothing re-runs.
  def test_a_shell_lost_after_a_statement_completed_is_not_replayed
    shell = ScriptedShell.new([:settings, Errno::ECONNRESET])
    conn = QueueConnection.new([shell, ScriptedShell.new])

    assert_raises(Errno::ECONNRESET) do
      @client.with_reusable_shell(conn) do |run|
        run.call('Get-VM')
        run.call('Stop-VM')
      end
    end

    assert_equal 1, conn.handed_out.size, 'a statement that already ran is never replayed'
  end

  # ------------------------------------------------------------------ the locks
  #
  # The registry of open runspace objects is shared state, so two guards exist:
  # one per connection, serializing the calls that ride that runspace, and one
  # over the registries themselves that is NEVER held across a network call.
  # A close that wanted both the registry and the key's mutex used to take the
  # key's mutex while still holding the registry, and the reopen path called a
  # locking close from inside the very mutex it was already holding — Ruby
  # mutexes are not reentrant, so either shape hangs the client forever rather
  # than raising.

  # The reopen path runs inside the connection's mutex. The close it owes the
  # dead runspace goes through the unlocked variant: had it taken the same
  # mutex again, this call would never return, so a timeout is the failure
  # signal here, not an assertion about the outcome.
  def test_the_reopen_path_does_not_deadlock_on_the_mutex_it_already_holds
    conn = QueueConnection.new([ScriptedShell.new([Errno::ECONNRESET]), ScriptedShell.new])

    out = within(5) { @client.with_reusable_shell(conn) { |run| run.call('Stop-VM') } }

    assert_equal '{}', out.stdout, 'the replay answered instead of hanging'
    assert_equal 2, conn.handed_out.size, 'the dead runspace was replaced once'
  end

  # A close waits for the calls riding that runspace: the worker below holds
  # the connection's mutex for the whole of its block, so the closer may only
  # hand the runspace back after that block ends. The handshake is two Queues,
  # so the interleaving is forced rather than hoped for.
  def test_close_waits_for_a_call_that_is_still_running
    # rubocop:disable Minitest/MultipleAssertions
    live = ScriptedShell.new
    conn = QueueConnection.new([live])
    @client.with_reusable_shell(conn) { |run| run.call('Get-VM') }

    inside_block = Queue.new
    block_may_exit = Queue.new

    worker = Thread.new do
      @client.with_reusable_shell(conn) do
        inside_block << true
        block_may_exit.pop
      end
    end

    inside_block.pop # from here the worker holds the connection's mutex
    closer = Thread.new { @client.close }

    assert_nil closer.join(0.25), 'close waits for the call riding the runspace'
    refute_predicate live, :closed?, 'and has not released the runspace yet'

    block_may_exit << true
    worker.join(5)

    refute_nil closer.join(5), 'close finishes once the call returns'
    refute_predicate closer, :alive?
    assert_predicate live, :closed?, 'and then hands the runspace back'
    # rubocop:enable Minitest/MultipleAssertions
  end

  # What close is for: the WinRM service caps the shells one user may hold, so
  # a released runspace must be followed by a fresh one on the next call, not
  # by a reference to a shell the service already forgot.
  def test_a_command_after_close_opens_a_fresh_shell
    # rubocop:disable Minitest/MultipleAssertions
    first = ScriptedShell.new
    second = ScriptedShell.new
    conn = QueueConnection.new([first, second])

    @client.with_reusable_shell(conn) { |run| run.call('Get-VM') }

    assert_equal 1, conn.handed_out.size

    @client.close

    assert_predicate first, :closed?, 'close hands the runspace back to the service'
    refute_predicate @client, :reusable?, 'close marks the execution unreusable'

    @client.with_reusable_shell(conn) { |run| run.call('Get-VM') }

    assert_equal 2, conn.handed_out.size, 'the next call opens a new runspace'
    assert_same second, conn.handed_out.last
    refute_predicate second, :closed?, 'and keeps it open'
    assert_equal 1, second.calls.size, 'a fresh runspace carries its settings again, in the opening run'
    refute_predicate @client, :reusable?, 'a later call does not make the closed execution reusable'
    # rubocop:enable Minitest/MultipleAssertions
  end

  private

  def build_offline_client
    OfflineClient.new(
      hyperv_endpoint: 'http://hyperv.example:5985/wsman',
      hyperv_username: 'test', hyperv_password: 'test'
    )
  end

  # Runs the block on a worker thread and fails when it has not answered in
  # time: the shape of a mutex taken twice by one thread is a hang, and a hang
  # cannot be observed from inside the thread that hangs.
  def within(seconds)
    error = result = nil
    thread = Thread.new do
      result = yield
    rescue StandardError => e
      error = e
    end
    thread.join(seconds)
    thread.kill if thread.alive?

    refute_predicate thread, :alive?, "timed out after #{seconds}s — the same signature as a mutex held twice"
    raise error if error

    result
  end
end
