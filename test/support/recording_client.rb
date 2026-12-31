# frozen_string_literal: true

# The offline client the request tests share. It answers the transport seam — run_cmd,
# run_cmdlist, run_wql — recording every call so a WinRmBudgetHelper budget
# can count them, and hands back configured answers.
#
# Recording units match the budget helper: one run_cmd/run_cmdlist call is
# one shell (each opens and closes its own), run_wql is one WQL read.
module TestSupport
  class RecordingClient < Fog::Hyperv::Compute::Real
    # answer: what JSON-parsing callers get back (they receive parsed data).
    # exec_answer: what skip_json callers get (the raw LocalExecOutput). Its
    # default is the clean 'DELETED' verdict, the one the destructive paths
    # read; tests overwrite it per scenario.
    attr_reader :recorded_shells, :recorded_wql
    attr_accessor :answer, :exec_answer

    def initialize(options = {})
      @recorded_shells = []
      @recorded_wql = []
      @answer = []
      @exec_answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('DELETED', '', 0)
      super
    end

    def run_cmd(cmd, **options)
      assert_no_loose_cmdlet_args!(cmd, options)
      @recorded_shells << [:run_cmd, cmd, options]
      # Raw-script callers (the SCVMM seam, the display summary, the removal
      # family) decode the raw output themselves: they receive the LocalExecOutput.
      options[:_skip_json] ? @exec_answer : @answer
    end

    def run_cmdlist(commands, **options)
      commands.each do |cmd, cmd_opts|
        assert_no_loose_cmdlet_args!(cmd, cmd_opts) if cmd_opts.is_a?(Hash)
      end
      @recorded_shells << [:run_cmdlist, commands, options]
      options[:skip_json] ? @exec_answer : @answer
    end

    def run_wql(query, **options)
      @recorded_wql << [query, options]
      {}
    end

    # Sets what the host prints for a raw-script call.
    def verdict=(stdout)
      @exec_answer = Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(stdout, '', 0)
    end

    # Every recorded call as run_cmdlist takes it: [[[command, arguments], ...], options].
    def list_calls
      @recorded_shells.map { |kind, call, options| kind == :run_cmdlist ? [call, options] : as_cmdlist(call, options) }
    end

    # The recorded run_cmd calls: [command, options].
    def cmd_calls
      @recorded_shells.filter_map { |kind, *call| call if kind == :run_cmd }
    end

    # The real transport only ever accepts underscore-namespaced
    # options on a script that no splat can bind; a loose key (e.g.
    # computer_name:) on a non-cmdlet source means a script was handed cmdlet
    # arguments and would silently vanish against the real seam. Nodes ride
    # _target_computer:. An assignment to a cmdlet call IS a cmdlet source:
    # the @Args splat lands on the call at the statement's end.
    ASSIGNED_CMDLET_SOURCE = /\A\$[A-Za-z_][A-Za-z0-9_]*\s*=\s*(?:\$[A-Za-z_][A-Za-z0-9_]*\s*\|\s*)?[A-Z][A-Za-z0-9]*-[A-Za-z0-9-]*\z/

    TRANSPORT_DEFAULTS = { _skip_json: false, _target_computer: nil, _operation_timeout: nil, _retryable: true }.freeze

    private

    # What the real run_cmd hands to run_cmdlist.
    def as_cmdlist(cmd, options)
      transport = TRANSPORT_DEFAULTS.merge(options.slice(*TRANSPORT_DEFAULTS.keys))
      [[[cmd, options.except(*TRANSPORT_DEFAULTS.keys)]], transport.transform_keys { |key| key.to_s.delete_prefix('_').to_sym }]
    end

    def assert_no_loose_cmdlet_args!(cmd, options)
      loose = options.keys.reject { |k| k.to_s.start_with?('_') }
      source = cmd.to_s
      return unless loose.any? && !source.match?(Fog::Hyperv::Utils::Winrm::CMDLET_SOURCE) && !source.match?(ASSIGNED_CMDLET_SOURCE)

      raise ArgumentError, "a raw script was given cmdlet arguments #{loose.inspect}; route nodes with _target_computer:"
    end

    # No WinRM connection is ever opened against recorded.invalid.
    def connect(_endpoint = nil)
      @connection = Struct.new(:logger).new(Struct.new(:level).new(nil))
    end
  end
end
