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
end
