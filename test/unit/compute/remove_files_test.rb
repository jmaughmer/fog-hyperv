# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/utils/contained_path'
require 'fog/hyperv/compute/requests/remove_files'

# A caller sweeping the bootdisk store (a machine's teardown, then the janitor
# over every machine's ISO) would otherwise pay one round trip per file and
# stop at the first already-gone path. remove_files lifts remove_file's
# contract to a batch: ONE script loops over every quoted path and prints one
# JSON array of { path, removed, error } rows, so a sweep of a hundred files is
# one round trip whose verdict is per file — removed=true deleted something,
# removed=false with a blank error found nothing to delete, a non-blank error
# (a folder, refused per file rather than deleted) stopped that one file
# without losing the others. The scope check is unchanged and comes first:
# EVERY { path:, root: } pair is validated before any traffic, so one bad entry
# refuses the whole call without touching the host.
class UnitRemoveFilesTest < Minitest::Test
  # The OfflineClient shape the sibling remove_file test established: connect
  # dials nothing and run_cmdlist records — which is also what run_cmd funnels
  # into.
  class RecordingClient < Fog::Hyperv::Compute::Real
    attr_reader :list_calls
    # What the batch script answers. The request's whole contract is built on
    # this body, so the tests that care about a particular answer set it here.
    attr_accessor :verdict

    def initialize(options)
      @list_calls = []
      @verdict = '[{"path":"C:\\\\store\\\\a.iso","removed":true,"error":""}]'
      super
    end

    private

    def connect(_endpoint = nil)
      @connection = Struct.new(:logger).new(Struct.new(:level).new(nil))
    end

    def run_cmdlist(commands, **options)
      @list_calls << [commands, options]
      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(@verdict, '', 0)
    end
  end

  ROOT = 'C:\ClusterStorage\Volume1\foreman-bootdisk'

  def setup
    @client = RecordingClient.new(hyperv_endpoint: 'http://recorded.invalid:5985/wsman')
  end

  def script
    commands, = @client.list_calls.first
    commands.map { |command, _args| command }.join("\n")
  end

  def transport_options
    _commands, options = @client.list_calls.first
    options
  end

  def targets
    [
      { path: "#{ROOT}\\6\\1c51c4ee\\full-host.iso", root: ROOT },
      { path: "#{ROOT}\\7\\2d62d5ff\\other-host.iso", root: ROOT },
      { path: "#{ROOT}\\8\\3e73e600\\third.iso", root: ROOT }
    ]
  end

  # --- one call, one script ----------------------------------------------------

  def test_three_files_are_removed_in_one_call
    @client.verdict = '[{"path":"a","removed":true,"error":""}]'

    @client.remove_files(targets: targets, computer_name: 'NODE2')

    assert_equal 1, @client.list_calls.size,
                 'a sweep must be one round trip: one script loops over every path'
    assert_equal 'NODE2', transport_options[:target_computer]
    assert transport_options[:skip_json],
           'the script renders its own ConvertTo-Json; the transport must not wrap it again'
  end

  def test_every_path_rides_the_one_array_and_stays_literal
    @client.remove_files(targets: targets)

    assert_match(/\$fogPaths = @\('/, script)
    # All three caller-named locations are in the script, doubled-quoted.
    targets.each { |target| assert_includes script, "'#{target[:path]}'" }
    assert_match(/Test-Path -LiteralPath \$p/, script)
    assert_match(/Remove-Item -LiteralPath \$p -Force/, script)
    refute_match(/(?<!Test)-Path/, script,
                 '-Path is wildcard semantics: one name can expand into a set')
    assert_match(/PSIsContainer/, script,
                 'a folder is refused per file, not recursively deleted')
    refute_match(/-ErrorAction\s+SilentlyContinue/i, script)
  end

  def test_empty_targets_answer_immediately_with_zero_calls
    answer = @client.remove_files(targets: [])

    assert_equal [], answer
    assert_empty @client.list_calls,
                 'nothing to delete must not open a shell, let alone run a script'
  end

  # --- the answer contract -----------------------------------------------------

  def test_the_answer_is_one_row_per_path_with_symbol_keys
    @client.verdict = '[{"path":"C:\\\\store\\\\a.iso","removed":true,"error":""},' \
                      '{"path":"C:\\\\store\\\\b.iso","removed":false,"error":""}]'

    rows = @client.remove_files(targets: targets)

    assert_equal 2, rows.size
    assert_equal({ path: 'C:\store\a.iso', removed: true, error: '' }, rows.first)
    assert_equal({ path: 'C:\store\b.iso', removed: false, error: '' }, rows.last)
  end

  def test_a_refused_folder_row_keeps_its_error_string
    @client.verdict = '[{"path":"C:\\\\store\\\\dir","removed":false,"error":"not a folder"}]'

    rows = @client.remove_files(targets: targets)

    refute rows.first[:removed]
    assert_equal 'not a folder', rows.first[:error]
  end

  # One locked file answers its own error row instead of aborting the batch:
  # under ErrorActionPreference = Stop an unwrapped Remove-Item stops the whole
  # foreach where it fails, and the files behind it never answer at all.
  def test_the_batch_answers_one_locked_file_instead_of_dying_with_it
    @client.remove_files(targets: targets)

    try_at = script.index('try {')
    remove_at = script.index('Remove-Item')
    catch_at = script.index('} catch {')

    assert try_at, 'the per-file delete is wrapped'
    assert_operator try_at, :<, remove_at, 'the delete rides inside the try'
    assert_operator remove_at, :<, catch_at, 'the catch answers the file that failed'
    assert_includes script, '$fogError = $_.Exception.Message'
  end

  def test_a_single_row_json_object_is_normalised_to_one_array
    # PowerShell collapses a one-element pipeline result to a bare object.
    @client.verdict = '{"path":"C:\\\\store\\\\a.iso","removed":true,"error":""}'

    rows = @client.remove_files(targets: targets)

    assert_instance_of Array, rows
    assert_equal 1, rows.size
    assert rows.first[:removed]
  end

  def test_an_answer_the_script_could_not_have_printed_raises
    @client.verdict = ''

    assert_raises Fog::Hyperv::Errors::RemovalVerdictUninterpretable do
      @client.remove_files(targets: targets)
    end
  end

  # --- validation: before any traffic ------------------------------------------

  def test_a_path_stepping_outside_its_root_raises_before_any_wire_call
    bad = [{ path: 'D:\elsewhere\a.iso', root: ROOT }]

    assert_raises Fog::Hyperv::Errors::InvalidDestructivePath do
      @client.remove_files(targets: bad)
    end
    assert_empty @client.list_calls
  end

  def test_an_escaping_path_raises_before_any_wire_call
    # $ is re-expanded by the shell and ` is its escape character: a name
    # carrying either never reaches the script, and nothing was dialed.
    ['C:\store\a$b.iso', 'C:\store/a.iso', 'C:store\a.iso', 'C:\store\..\a.iso'].each do |path|
      assert_raises Fog::Hyperv::Errors::InvalidDestructivePath do
        @client.remove_files(targets: [{ path: path, root: 'C:\store' }])
      end
    end

    assert_empty @client.list_calls
  end

  def test_one_bad_entry_refuses_the_whole_call_before_any_traffic
    mixed = targets + [{ path: 'C:\Windows\a.iso', root: ROOT }]

    assert_raises Fog::Hyperv::Errors::InvalidDestructivePath do
      @client.remove_files(targets: mixed)
    end
    assert_empty @client.list_calls,
                 'a script that died on entry seven would leave one to six already deleted'
  end

  def test_a_blank_root_raises_before_any_wire_call
    assert_raises Fog::Hyperv::Errors::InvalidDestructivePath do
      @client.remove_files(targets: [{ path: "#{ROOT}\\a.iso", root: '' }])
    end
    assert_empty @client.list_calls
  end

  def test_a_name_carrying_a_single_quote_is_quoted_not_refused
    @client.remove_files(targets: [{ path: "C:\\store\\it's.iso", root: 'C:\store' }])

    assert_includes script, "'C:\\store\\it''s.iso'"
  end
end
