# frozen_string_literal: true

require 'test_helper'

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

    # W1: the connection hands out ONE shell object and the client keeps it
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

  # The settings are session state, and the runspace is now session-long: they
  # ride the shell's OPENING — one run, before any command — and the reused
  # shell keeps them for every later call. Prepending them to each first call
  # re-paid the same bytes on every shell the client ever opened, and the old
  # per-call shell made that every call.
  def test_the_settings_ride_the_shell_opening_once
    assert_includes @shell.calls.first, "$ProgressPreference = 'SilentlyContinue'"

    command_run = @shell.calls.find { |call| call.include?('Get-VM') }
    refute_includes command_run, 'ProgressPreference',
                    'the settings belong to the runspace, not to each script'

    @client.run_cmd('Get-VM', _skip_json: true)

    settings_runs = @shell.calls.count { |call| call.include?('$ProgressPreference') }
    assert_equal 1, settings_runs, 'a reused runspace is not configured twice'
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
        2150858843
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

      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('{}', '', 0)
    end

    def close
      @closed = true
    end

    def closed?
      @closed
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

  def test_a_shell_lost_on_the_first_run_is_reopened_and_the_call_replays
    # rubocop:disable Minitest/MultipleAssertions
    dead = ScriptedShell.new([:settings, :command])
    fresh = ScriptedShell.new
    conn = QueueConnection.new([dead, fresh])

    # Prime the cache: the first call opens dead, uses it once, and keeps it.
    @client.send(:with_reusable_shell, conn) { |run| run.call('Get-VM') }
    # The service forgot the runspace before the next call's first command.
    dead.queue(Errno::ECONNRESET)

    out = @client.send(:with_reusable_shell, conn) { |run| run.call('Stop-VM') }

    assert_equal '{}', out.stdout, 'the replayed call answered normally'
    assert_predicate dead, :closed?, 'the lost runspace is handed back before the reopen'
    assert_equal 2, conn.handed_out.size, 'exactly one reopen'
    assert_equal 2, fresh.calls.size, 'the reopened shell gets its settings and the replay, nothing else'
    assert_equal 'Stop-VM', fresh.calls.last
    # rubocop:enable Minitest/MultipleAssertions
  end

  def test_the_wsman_shell_not_found_fault_licenses_the_same_replay
    dead = ScriptedShell.new([:settings, :command])
    fresh = ScriptedShell.new
    conn = QueueConnection.new([dead, fresh])
    @client.send(:with_reusable_shell, conn) { |run| run.call('Get-VM') }
    dead.queue(FakeWinRM::WinRMWSManFault.new('The WS-Management service cannot find the shell (2150858843)'))

    out = @client.send(:with_reusable_shell, conn) { |run| run.call('Stop-VM') }

    assert_equal '{}', out.stdout
    assert_predicate dead, :closed?
  end

  # The other side of the once-only rule: the first statement COMPLETED, so
  # its side effect happened, and a shell lost at the second statement is the
  # machine's answer, not a pause. Nothing re-runs.
  def test_a_shell_lost_after_a_statement_completed_is_not_replayed
    shell = ScriptedShell.new([:settings, :command, Errno::ECONNRESET])
    conn = QueueConnection.new([shell, ScriptedShell.new])

    assert_raises(Errno::ECONNRESET) do
      @client.send(:with_reusable_shell, conn) do |run|
        run.call('Get-VM')
        run.call('Stop-VM')
      end
    end

    assert_equal 1, conn.handed_out.size, 'a statement that already ran is never replayed'
  end
end
