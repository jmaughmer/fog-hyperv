# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/compute/models/server'

# Server#destroy(underlying:) unregisters a machine and may empty its folder —
# two different promises, and the old code guessed the bigger one from a path
# suffix: a VM named vm stored under C:\VMs\my-other-vm matched end_with? and
# had the WRONG folder deleted, recursively. The default is now the smaller
# promise, and the opt-in is verified rather than trusted: the folder must end
# with the machine's name as a whole segment, must not be a root, must not be a
# junction/symlink or hidden location, and must hold this machine's own config
# files and no other machine's — read in one script before anything mutates.
class UnitServerDestroyTest < Minitest::Test
  class FakeCompute
    attr_reader :calls
    # A queue the folder proof and a later teardown can answer differently:
    # each run_cmd takes the next queued answer, and an empty queue answers
    # the valid folder proof so tests queue only what they want to change.
    attr_accessor :contents_answer, :answers

    # The mode predicate every fog client answers; the double stands in for a
    # direct-mode client unless a test flips it.
    attr_writer :scvmm

    def scvmm?
      @scvmm ||= false
    end

    def initialize
      @calls = []
      @contents_answer = 'NAMES:web1.vmcx|web1.vmrs'
      @answers = []
    end

    def run_cmd(script, **options)
      loose = options.keys.reject { |k| k.to_s.start_with?('_') }
      if loose.any? && !script.to_s.match?(Fog::Hyperv::Utils::Winrm::CMDLET_SOURCE)
        raise ArgumentError, "a raw script was given cmdlet arguments #{loose.inspect}; route nodes with _target_computer:"
      end

      @calls << [:read, script, options]
      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(@answers.shift || contents_answer, '', 0)
    end

    def remove_vm(**options)
      @calls << [:remove_vm, options]
      {}
    end

    def remove_item(**options)
      @calls << [:remove_item, options]
      true
    end
  end

  PATH = 'C:\VMs\web1'

  def build_server(name: 'web1', path: PATH)
    @service = FakeCompute.new
    Fog::Hyperv::Compute::Server.new(
      service: @service, id: 'E8F37F42-1111-2222-3333-444455556666',
      name: name, path: path, computer_name: 'NODE1'
    )
  end

  def call_kinds
    @service.calls.map(&:first)
  end

  # The smaller promise is the default: unregistering is what destroy was
  # asked for, and no folder is touched without the caller saying so.
  def test_destroy_without_underlying_never_touches_a_folder
    assert build_server.destroy

    assert_equal [:remove_vm], call_kinds
  end

  # The old guess, pinned as the regression it was: a machine named vm whose
  # folder is my-other-vm matched the suffix and had that folder — with
  # somebody else's machines in it — recursively deleted. Today the default
  # deletes nothing, and the opt-in refuses the folder (the last segment is
  # not the machine's name).
  def test_a_sibling_suffix_of_the_name_no_longer_proves_the_folder
    build_server(name: 'vm', path: 'C:\VMs\my-other-vm').destroy

    assert_equal [:remove_vm], call_kinds

    assert_raises(Fog::Hyperv::Errors::UnsafeDeletion) do
      build_server(name: 'vm', path: 'C:\VMs\my-other-vm').destroy(underlying: true)
    end
    assert_empty @service.calls, 'the refusal precedes every mutation'
  end

  # The verified opt-in runs one script and only then mutates: read,
  # unregister, folder.
  def test_underlying_reads_before_it_mutates
    assert build_server.destroy(underlying: true)

    assert_equal %i[read remove_vm remove_item], call_kinds
  end

  # The one proof script asks both halves of the question (exists, contents)
  # of the machine that owns the folder, raw.
  def test_the_proof_script_is_one_read_of_exists_and_contents
    build_server.destroy(underlying: true)
    _kind, script, options = @service.calls.first

    assert_includes script, 'Test-Path -LiteralPath'
    # The walk is an explicit queue: Get-ChildItem -Recurse descends through a
    # child junction, and a proof that walks through one never sees it.
    assert_includes script, 'System.Collections.Generic.Queue'
    assert_includes script, '[System.IO.DirectoryInfo]::new($fogCur).GetFileSystemInfos()'
    assert_includes script, 'if ($fogEntry.Attributes -band [IO.FileAttributes]::ReparsePoint) { $fogNested = $true; break }',
                    'every entry is inspected before it is entered'
    refute_includes script, '-Recurse', 'no recursion that could delete through a junction'
    assert options[:_skip_json]
  end

  # The node rides the call's routing meta-argument. As a loose cmdlet
  # argument the name binds to nothing on a raw script, and an empty stdout from
  # that read means the proof refusing its own destroy.
  def test_the_proof_rides_the_machines_own_computer
    build_server.destroy(underlying: true)
    _kind, _script, options = @service.calls.first

    assert_equal 'NODE1', options[:_target_computer]
    assert_nil options[:computer_name]
  end

  # The folder delete that follows is the recursive one destroy opted into,
  # against the path the caller named.
  def test_the_folder_delete_follows_the_verified_proof
    build_server.destroy(underlying: true)
    _kind, remove = @service.calls.last

    assert_equal PATH, remove[:path]
    assert remove[:recurse]
  end

  # A root holds every machine on the volume. The segment check catches the
  # drive root (its last segment is not the machine name) and the CSV root
  # refuses on its own rule.
  def test_underlying_refuses_a_root
    assert_raises(Fog::Hyperv::Errors::UnsafeDeletion) do
      build_server(path: 'C:\\').destroy(underlying: true)
    end
    assert_raises(Fog::Hyperv::Errors::UnsafeDeletion) do
      build_server(name: 'Volume1', path: 'C:\ClusterStorage\Volume1').destroy(underlying: true)
    end
    assert_empty @service.calls
  end

  # A trailing separator on a CSV volume folder is the same volume: the root
  # rule matches with the separators included, and it refuses before any
  # read is even dialled.
  def test_underlying_refuses_a_cluster_shared_volume_root_with_a_trailing_separator
    assert_raises(Fog::Hyperv::Errors::UnsafeDeletion) do
      build_server(name: 'Volume1', path: 'C:\ClusterStorage\Volume1\\').destroy(underlying: true)
    end

    assert_empty @service.calls, 'the root refusal precedes even the proof read'
  end

  # Another machine's config file in the folder means the folder holds more
  # than the machine being destroyed — no read answer licenses that delete.
  def test_underlying_refuses_a_folder_holding_another_machines_config
    server = build_server
    @service.contents_answer = 'NAMES:web1.vmcx|other1.vmcx'

    assert_raises(Fog::Hyperv::Errors::UnsafeDeletion) { server.destroy(underlying: true) }
    assert_equal [:read], call_kinds, 'the failed proof read once and mutated nothing'
  end

  # Attribution is exact on the base name: Xweb1 is not web1 with a
  # separator-tolerant match, and a trailing separator on the folder must not
  # turn the check into a prefix or suffix one.
  def test_underlying_refuses_a_config_name_that_merely_ends_with_the_machine_name
    server = build_server(path: 'C:\VMs\web1\\')
    @service.contents_answer = 'NAMES:web1.vmcx|Xweb1.vmcx'

    assert_raises(Fog::Hyperv::Errors::UnsafeDeletion) { server.destroy(underlying: true) }
    assert_equal [:read], call_kinds
  end

  # A trailing separator names the same folder, and doubled separators inside
  # the path name it too: the segment check reads segments, not characters, so
  # neither shape refuses and neither one is mistaken for a root.
  def test_underlying_accepts_the_same_folder_written_with_extra_separators
    server = build_server(path: 'C:\VMs\web1\\')

    assert server.destroy(underlying: true)
    assert_equal %i[read remove_vm remove_item], call_kinds

    server = build_server(path: 'C:\VMs\\\\web1')

    assert server.destroy(underlying: true)
    assert_equal %i[read remove_vm remove_item], call_kinds
  end

  # The folder must positively hold THIS machine's config: a folder of nobody's
  # files, or only .vmrs runtime files, is not proven to be the machine's home.
  def test_underlying_refuses_a_folder_without_this_machines_config
    server = build_server
    @service.contents_answer = 'NAMES:web1.vmrs'

    assert_raises(Fog::Hyperv::Errors::UnsafeDeletion) { server.destroy(underlying: true) }
    assert_equal [:read], call_kinds
  end

  # An answer this rule does not know (truncated output, a shell error
  # rendered as text) licenses nothing: the caller opted into the delete,
  # and the proof failed to arrive.
  def test_underlying_refuses_when_the_read_answers_garbage
    server = build_server
    @service.contents_answer = 'Cannot find path because it does not exist'

    assert_raises(Fog::Hyperv::Errors::UnsafeDeletion) { server.destroy(underlying: true) }
    assert_equal [:read], call_kinds
  end

  # A folder that IS a junction or symlink holds no bytes of its own — its
  # target does — so the recursive delete is voided before it starts.
  def test_underlying_refuses_a_folder_that_is_a_reparse_point
    server = build_server
    @service.contents_answer = 'KEEP:REPARSE'

    error = assert_raises(Fog::Hyperv::Errors::UnsafeDeletion) { server.destroy(underlying: true) }

    assert_match(/junction or symlink/, error.message)
    assert_equal [:read], call_kinds, 'nothing was unregistered and nothing was deleted'
  end

  # A hidden folder is a default or system location, not a machine's placed
  # home, so its recursive delete is voided too.
  def test_underlying_refuses_a_hidden_folder
    server = build_server
    @service.contents_answer = 'KEEP:HIDDEN'

    error = assert_raises(Fog::Hyperv::Errors::UnsafeDeletion) { server.destroy(underlying: true) }

    assert_match(/hidden/, error.message)
    assert_equal [:read], call_kinds
  end

  # PS 5.1 Remove-Item -Recurse deletes THROUGH a child junction into its
  # target, so a reparse on any nested entry voids the recursion even when the
  # folder itself is a plain folder.
  def test_underlying_refuses_a_folder_holding_a_nested_reparse_point
    server = build_server
    @service.contents_answer = 'KEEP:NESTED-REPARSE'

    error = assert_raises(Fog::Hyperv::Errors::UnsafeDeletion) { server.destroy(underlying: true) }

    assert_match(/nested entry/, error.message)
    assert_equal [:read], call_kinds
  end

  # A KEEP verdict this rule has no reason recorded for is still a KEEP: an
  # unknown reason refuses exactly like a known one rather than defaulting to
  # a delete.
  def test_underlying_refuses_an_unknown_keep_verdict
    server = build_server
    @service.contents_answer = 'KEEP:SOMETHING-NEW'

    assert_raises(Fog::Hyperv::Errors::UnsafeDeletion) { server.destroy(underlying: true) }
    assert_equal [:read], call_kinds
  end

  # A folder already gone is not a failure: the unregister was the request,
  # and there is simply nothing left to remove.
  def test_underlying_removes_nothing_when_the_folder_is_already_absent
    server = build_server
    @service.contents_answer = 'ABSENT'

    assert server.destroy(underlying: true)

    assert_equal %i[read remove_vm], call_kinds
  end

  # The husk the unregister emptied answers DIRS-ONLY: no file remains,
  # nothing foreign can — the standalone proof reads it as deletable and
  # the opt-in delete proceeds on the verified verdict.
  def test_underlying_deletes_the_husk_the_unregister_left
    server = build_server
    @service.contents_answer = 'DIRS-ONLY'

    assert server.destroy(underlying: true)

    assert_equal %i[read remove_vm remove_item], call_kinds
  end

  # The machine's GUID is an attribution too: Hyper-V names config files by
  # id as readily as by name.
  def test_underlying_accepts_the_config_named_by_the_machine_guid
    server = build_server
    @service.contents_answer = 'NAMES:e8f37f42-1111-2222-3333-444455556666.vmcx'

    assert server.destroy(underlying: true)

    assert_equal %i[read remove_vm remove_item], call_kinds
  end

  # The shape of a modern Hyper-V config folder: the .vmcx is not in
  # the folder itself but one level down under Virtual Machines\, beside a
  # GUID-named data directory. The read recurses and answers names only, and
  # attribution matches on the base name of every name it found.
  def test_underlying_attributes_the_nested_config_folder_the_host_writes
    server = build_server
    @service.contents_answer = 'NAMES:Virtual Machines|E8F37F42-1111-2222-3333-444455556666|' \
                               'e8f37f42-1111-2222-3333-444455556666.vmcx|' \
                               'e8f37f42-1111-2222-3333-444455556666.vmgs|' \
                               'e8f37f42-1111-2222-3333-444455556666.VMRS'

    assert server.destroy(underlying: true)

    assert_equal %i[read remove_vm remove_item], call_kinds
  end

  # Nested is no hiding place: another machine's config one level down is the
  # same foreign file the top-level rule already refuses.
  def test_underlying_refuses_a_nested_foreign_config_file
    server = build_server
    @service.contents_answer = 'NAMES:Virtual Machines|other1.vmcx|' \
                               'e8f37f42-1111-2222-3333-444455556666.vmcx'

    assert_raises(Fog::Hyperv::Errors::UnsafeDeletion) { server.destroy(underlying: true) }
    assert_equal [:read], call_kinds, 'the failed proof read once and mutated nothing'
  end

  # Names are joined on '|' because ';' is a legal NTFS filename character: a
  # ';'-joined transport would slice one name into two harmless fragments and
  # a config named a;b.vmcx of a foreign machine would read as nobody's.
  def test_the_read_delimits_names_on_a_pipe_because_a_semicolon_is_a_legal_filename_character
    server = build_server
    @service.contents_answer = 'NAMES:web1.vmcx|a;b.txt'

    assert server.destroy(underlying: true)
    assert_equal %i[read remove_vm remove_item], call_kinds

    server = build_server
    @service.contents_answer = 'NAMES:web1.vmcx|other1;2.vmcx'

    assert_raises(Fog::Hyperv::Errors::UnsafeDeletion) { server.destroy(underlying: true) }
    assert_equal [:read], call_kinds
  end

  # The quote in the path must not close its own literal — one apostrophe in
  # a machine name is legal and the read is still a script string.
  def test_the_read_escapes_the_path_it_carries
    server = build_server(name: "we'eb1", path: "C:\\VMs\\we'eb1")
    @service.contents_answer = "NAMES:we'eb1.vmcx"

    server.destroy(underlying: true)

    _kind, script, = @service.calls.first

    assert_includes script, "'C:\\VMs\\we''eb1'"
  end

  # --- #teardown: one script, and nothing leaves that script unproven -------

  # A disk the child scan cannot clear is kept — the keep rides a flag the
  # whole script shares, so one kept disk holds the folder back too, and
  # without the folder opt-in the folder is not even mentioned.
  def test_teardown_keeps_what_the_child_scan_cannot_clear
    server = build_server
    server.teardown(delete_vhd_paths: ['C:\VMs\web1\web1.vhdx'], underlying: false)

    _kind, script, = @service.calls.last

    assert_includes script, '$fogKept = $false'
    assert_includes script, 'if ($fogKids.Count -gt 0) { $fogKept = $true',
                    'a disk a child names is kept and flags the script'
    assert_includes script, 'elseif ($fogUnread.Count -gt 0) { $fogKept = $true',
                    'a disk whose siblings could not be read is kept too'
    assert_includes script, 'Get-VHD -Path ([Management.Automation.WildcardPattern]::Escape($fogFile.FullName)) -ErrorAction Stop',
                    'the shared fail-closed scan rides the teardown script, bracketed names included'
    refute_includes script, 'KEPT-FOLDER', 'without the opt-in there is no folder to keep'
  end

  # A disk on a file share is deleted when the session can open the share, and reported when it cannot.
  def test_teardown_takes_a_disk_on_a_file_share
    share = '\\\\files.example.com\\vms\\web1\\web1.vhdx'
    build_server.teardown(delete_vhd_paths: [share, 'C:\VMs\web1\web1.vhdx'])
    _kind, script, = @service.calls.last

    assert_includes script, "$fogTarget = '#{share}'"
    assert_equal 1, script.scan('KEPT-UNREACHABLE').size, 'only the share is asked whether it can be opened'
    assert_operator script.index('KEPT-UNREACHABLE'), :<, script.index("$fogTarget = 'C:")
  end

  # The folder opt-in's delete rides the FUSED proof: the reparse-safe
  # walk runs inside the same script — after the unregister and the disk
  # sweep, right before the delete — so nothing can plant a junction between
  # proof and delete. The delete fires only on a proven verdict.
  def test_teardown_fuses_the_folder_proof_before_the_delete
    server = build_server
    server.teardown(delete_vhd_paths: ['C:\VMs\web1\web1.vhdx'], underlying: true)

    _kind, script, = @service.calls.last

    assert_includes script, '$fogProof = & {',
                    'the proof walk rides the same script as the delete'
    assert_includes script, 'KEEP:NESTED-REPARSE', 'the reparse-safe verdicts ride'
    assert_operator script.index('Remove-VM -VM $fogVm -Force'), :<, script.index('$fogProof = & {'),
                    'the proof runs after the machine is unregistered'
    assert_operator script.index('KEPT-CHAIN'), :<, script.index('$fogProof = & {'),
                    'and after the disk sweep — the TOCTOU gap between proof and delete is closed'
    assert_includes script, "else { Remove-Item -LiteralPath 'C:\\VMs\\web1' -Recurse -Force }",
                    'the folder delete rides only the proven verdict branch'
    assert_includes script, 'FOREIGN-CONFIG', 'the attribution check mirrors the Ruby-side proof'
  end

  # The containment legs still refuse before ANY wire: a folder whose last
  # segment is not the machine's name never reaches a mutating shell.
  def test_the_containment_refusal_rides_before_any_call
    server = build_server
    server.path = 'C:\VMs\some-other-folder'

    error = assert_raises(Fog::Hyperv::Errors::UnsafeDeletion) { server.teardown(underlying: true) }

    assert_match(/last path segment/, error.message)
    assert_empty @service.calls, 'a containment refusal dials nothing'
  end

  # A Saved machine holds its running state in the saved-state file: Stop-VM
  # has nothing running to turn off there, so the saved state is discarded
  # first and only a non-Off, non-Saved machine rides the hard stop.
  def test_a_saved_machine_loses_its_saved_state_before_the_unregister
    server = build_server
    server.teardown

    _kind, script, = @service.calls.last

    assert_includes script, "if ($fogVm.State -eq 'Saved' -or $fogVm.State -eq 'SavedCritical') {"
    assert_includes script, '$null = Remove-VMSavedState -VM $fogVm'
    assert_includes script, "} elseif ($fogVm.State -ne 'Off') {"
    assert_includes script, '$null = Stop-VM -VM $fogVm -TurnOff -Force'
    assert_operator script.index('Remove-VMSavedState'), :<, script.index('Remove-VM -VM $fogVm -Force'),
                    'the saved state goes before the machine is unregistered'
  end

  # The SCVMM mode removes through the VMM server: the host's own unregister
  # cmdlets answer nothing there, and a teardown that ran "successfully"
  # without unregistering is worse than a refusal.
  def test_teardown_refuses_in_scvmm_mode_before_any_call
    server = build_server
    @service.scvmm = true

    error = assert_raises(Fog::Hyperv::Errors::OperationRefused) { server.teardown }

    assert_match(/remove_scvmm_vm/, error.message)
    assert_empty @service.calls, 'a refused teardown dials nothing'
  end

  # The BIOS/firmware and UEFI security associations read the host's own
  # cmdlets; an SCVMM machine answers through the VMM server, where those
  # reads have no counterpart.
  def test_the_direct_mode_associations_refuse_in_scvmm_mode
    server = build_server
    @service.scvmm = true

    assert_match(/SCVMM mode/, assert_raises(Fog::Hyperv::Errors::OperationRefused) { server.bios }.message)
    assert_match(/SCVMM mode/, assert_raises(Fog::Hyperv::Errors::OperationRefused) { server.security }.message)
    assert_empty @service.calls, 'a refused association dials nothing'
  end

  # The machine is already unregistered when keeps arrive, so a keep is a
  # warning the operator can act on, never a failed teardown. The fused
  # shape answers in ONE script: the keeps it emits are the warnings.
  def test_keeps_are_logged_and_teardown_still_succeeds
    server = build_server
    @service.answers = ["KEPT-CHAIN C:\\VMs\\web1\\web1.vhdx\nKEPT-FOLDER C:\\VMs\\web1 :: DISKS-KEPT"]
    warnings = []

    Fog::Logger.stub(:warning, ->(msg) { warnings << msg }) do
      assert server.teardown(delete_vhd_paths: ['C:\VMs\web1\web1.vhdx'], underlying: true)
    end

    assert_equal 1, @service.calls.size, 'the fused teardown is ONE script'
    assert_equal 2, warnings.size
    assert(warnings.all? { |w| w.include?('kept what it could not prove safe to delete') })
    assert_includes warnings.first, 'KEPT-CHAIN C:\VMs\web1\web1.vhdx'
    assert_includes warnings.last, 'KEPT-FOLDER C:\VMs\web1 :: DISKS-KEPT'
  end
end
