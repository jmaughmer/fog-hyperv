# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/compute/models/vhd'

# The VHD destroy path carried three failure modes: a "#{path}.*" sibling glob
# reaching Remove-Item's wildcard -Path, no look at the checkpoint (differencing)
# chain above the file, and a whole-machine-folder delete licensed by Test-Path —
# which answers $false for an unreadable folder exactly as for an empty one. All
# three now live in ONE script on ONE shell: scan the chain, delete the one
# literal file, clean the machine's own folder only on a count that ran. The
# script answers one verdict word and this file pins every branch of it.
class UnitVhdDestroyTest < Minitest::Test
  # Stands in for the compute service with the calls this model makes, recorded
  # rather than sent; the answer word is dialable because every branch of the
  # contract is an answer the shell can give.
  class FakeCompute
    attr_reader :cmdlists
    attr_accessor :answer

    def initialize
      @cmdlists = []
      @answer = 'DELETED'
    end

    def run_cmdlist(commands, **options)
      @cmdlists << [commands, options]
      Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(answer, '', 0)
    end
  end

  VHD_PATH = 'C:\ClusterStorage\Volume1\web1\web1.vhdx'
  VMPATH = 'C:\ClusterStorage\Volume1\web1'

  def build_vhd(path: VHD_PATH, vm_name: 'web1', computer_name: 'NODE1')
    @service = FakeCompute.new
    Fog::Hyperv::Compute::Vhd.new(
      service: @service,
      vm: Struct.new(:name).new(vm_name),
      path: path,
      computer_name: computer_name
    )
  end

  def script
    @service.cmdlists.first.first.first.first
  end

  # One script is one shell: the old path cost two round trips and their
  # shell opens (the wire budget for this operation is one).
  def test_destroy_rides_exactly_one_script
    build_vhd.destroy

    commands, options = @service.cmdlists.first

    assert_equal 1, @service.cmdlists.size
    assert_equal 1, commands.size
    assert_equal({ skip_json: true, target_computer: 'NODE1', retryable: false }, options)
  end

  # The glob was the sibling-deletion mechanism: web[12].vhdx.* through -Path
  # was a character class, not a file list. One literal path rides now.
  def test_the_script_deletes_one_literal_file_and_no_glob
    build_vhd.destroy

    assert_includes script, "$fogTarget = '#{VHD_PATH}'"
    assert_includes script, 'Remove-Item -LiteralPath $fogTarget -Force'
    refute_includes script, "#{VHD_PATH}.*"
  end

  # ABSENT is decided by one Test-Path before any scan runs: a missing file
  # must not cost a folder listing, and a folder the listing refuses must not
  # be able to surface as the answer for a file that was never there.
  def test_absent_is_decided_before_any_scan_and_the_old_name_is_gone
    build_vhd.destroy

    assert_operator script.index("'ABSENT'"), :<, script.index('Get-ChildItem'),
                    'the already-gone verdict is decided before the scan could fail on its folder'
    assert_includes script, '$fogTarget'
    refute_includes script, '$fogKill', 'the old kill-list name is gone from the script'
  end

  # A child disk naming the file as its parent is the checkpoint shape; the
  # scan runs before anything is removed, and its answer stops the delete.
  def test_a_child_disk_in_the_chain_refuses_before_anything_is_removed
    vhd = build_vhd
    @service.answer = 'CHAIN'

    assert_raises(Fog::Hyperv::Errors::CheckpointChainRefused) { vhd.destroy }
  end

  def test_the_script_scans_the_chain_before_the_delete
    build_vhd.destroy

    scan = script.index('Get-VHD')
    delete = script.index('Remove-Item')

    assert scan, 'the chain scan must be in the script'
    assert_operator scan, :<, delete, 'the scan runs before the delete in the rendered script'
    assert_includes script, 'ParentPath'
  end

  # A file that is already gone is an error — the old Remove-Item answered it
  # as a Stop error, and a caller who asked to delete what is not there has a
  # right to know, not a silent true. It is the plain not-found PSError: the
  # chain was never in question, so the chain refusal would misname the failure.
  def test_a_file_that_was_already_gone_raises
    vhd = build_vhd
    @service.answer = 'ABSENT'

    error = assert_raises(Fog::Hyperv::Errors::PSError) { vhd.destroy }
    assert_includes error.message, 'cannot find'
    refute_kind_of Fog::Hyperv::Errors::CheckpointChainRefused, error
  end

  # A candidate disk that cannot be read might name the target as its parent:
  # the scan fails closed, and the refusal names how many disks stayed dark.
  def test_an_unreadable_candidate_refuses_with_its_detail
    vhd = build_vhd
    @service.answer = "UNREADABLE\nC:\\ClusterStorage\\Volume1\\web1\\locked.avhdx"

    error = assert_raises(Fog::Hyperv::Errors::CheckpointChainRefused) { vhd.destroy }
    assert_includes error.message, 'locked.avhdx'
    assert_includes error.message, '1 candidate disk(s)'
  end

  # Anything the shell answers that is not a verdict is an error, never a
  # guess: a truncated or garbled reply says nothing about whether the file
  # still exists.
  def test_an_unrecognised_answer_is_an_error_not_a_guess
    vhd = build_vhd
    @service.answer = 'DELET'

    error = assert_raises(Fog::Hyperv::Errors::PSError) { vhd.destroy }
    assert_includes error.message, 'DELET', 'the unexpected answer text rides the error it explains'
  end

  # The folder arm used to run Test-Path root\* — a wildcard test whose
  # $false answer licensed Remove-Item -Recurse -Force on the machine folder.
  # The count guard replaces both halves and rides the same script.
  def test_the_folder_cleanup_is_licensed_by_a_count_that_ran
    build_vhd.destroy

    assert_includes script, 'Get-ChildItem -LiteralPath $fogDir -Force'
    assert_includes script, '$fogLeft.Count -eq 0'
    refute_includes script, '-Recurse'
  end

  # The folder the cleanup may take is exactly the one the script was told
  # about — named by the file it just deleted.
  def test_the_folder_the_cleanup_may_take_is_the_files_own
    build_vhd.destroy

    assert_includes script, "$fogDir = '#{VMPATH}'"
    assert_includes script, 'Remove-Item -LiteralPath $fogDir -Force'
  end

  # The parent-folder-equals-machine-name condition is the scope guard that
  # keeps this from reaching a folder holding more than this machine; on a
  # mismatch the script carries no folder arm at all — the file still deletes.
  # The chain scan may still list files (read-only, scoped to this disk's
  # children); it is the folder's own cleanup — listing for a count and any
  # delete of $fogDir — that must vanish.
  def test_the_folder_is_left_alone_when_the_folder_is_not_the_machines
    build_vhd(vm_name: 'some-other-machine').destroy

    refute_includes script, '$fogLeft'
    refute_includes script, 'Remove-Item -LiteralPath $fogDir'
    assert_includes script, 'ParentPath'
    assert_includes script, 'Remove-Item -LiteralPath $fogTarget -Force'
  end

  # An orphan VHD — the collection path binds no vm — destroys without
  # crashing on a nil vm, and without licensing folder cleanup: nothing
  # proves the folder is any VM's. The file still deletes, and the verdict
  # path runs as usual.
  def test_an_orphan_vhd_deletes_its_file_without_cleaning_any_folder
    @service = FakeCompute.new
    vhd = Fog::Hyperv::Compute::Vhd.new(
      service: @service,
      path: VHD_PATH,
      computer_name: 'NODE1'
    )

    assert vhd.destroy, 'the verdict path must run for a vm-less VHD'

    refute_includes script, '$fogLeft', 'the folder arm must be absent for an orphan disk'
    refute_includes script, 'Remove-Item -LiteralPath $fogDir'
    assert_includes script, 'Remove-Item -LiteralPath $fogTarget -Force'
  end

  # A path this side cannot name exactly is a scope this side cannot bound.
  # Brackets are the legal-name case the OLD refusal punished (NTFS permits
  # them and -LiteralPath binds them as themselves); the unprovable shapes are
  # the wildcards -Path would have expanded, the relative shapes, and roots.
  def test_an_unprovable_path_is_refused_before_any_service_call
    ['C:\VMs\web*\disk.vhdx', 'C:\VMs\web?.vhdx', 'VMs\web1\disk.vhdx',
     'C:\VMs\..\disk.vhdx', 'C:\\'].each do |value|
      @service = FakeCompute.new
      vhd = Fog::Hyperv::Compute::Vhd.new(
        service: @service,
        vm: Struct.new(:name).new('web1'),
        path: value,
        computer_name: 'NODE1'
      )

      assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath, "#{value.inspect} must be refused") do
        vhd.destroy
      end
      assert_empty @service.cmdlists, "#{value.inspect} must not reach the wire"
    end
  end

  # A disk directly on a bare drive root splits to "C:"; joining the parent
  # components must put the trailing backslash back so the scan reads C:\.
  def test_a_disk_on_a_bare_drive_root_scans_the_root
    build_vhd(path: 'C:\disk.vhdx').destroy

    assert_includes script, "$fogDir = 'C:\\'"
    refute_includes script, "$fogDir = 'C:'"
  end

  def test_a_disk_on_a_file_share_is_deleted_or_reported
    share = '\\\\files.example.com\\vms\\web1\\web1.vhdx'

    assert build_vhd(path: share).destroy
    assert_operator script.index('KEPT-UNREACHABLE'), :<, script.index("'ABSENT'")

    vhd = build_vhd(path: share)
    @service.answer = "KEPT-UNREACHABLE #{share}"
    error = assert_raises(Fog::Hyperv::Errors::OperationRefused) { vhd.destroy }

    assert_match(/cannot open the share/, error.message)
  end

  # Brackets are the name the old refusal punished: a legal NTFS name now
  # rides as itself.
  def test_a_bracketed_name_is_a_legal_file_and_rides
    build_vhd(path: 'C:\VMs\web[12]\disk.vhdx', vm_name: 'web[12]').destroy

    assert_includes script, %q($fogTarget = 'C:\VMs\web[12]\disk.vhdx')
  end

  # A name carrying a quote closes its own single-quoted literal unless the
  # renderer doubles it — the one escape the rendered script still depends on.
  def test_a_quote_in_the_path_is_doubled_not_left_to_break_the_script
    build_vhd(path: "C:\\VMs\\we'eb1\\disk.vhdx", vm_name: "we'eb1").destroy

    assert_includes script, "$fogTarget = 'C:\\VMs\\we''eb1\\disk.vhdx'"
  end
end
