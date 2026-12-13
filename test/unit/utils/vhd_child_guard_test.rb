# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/utils/vhd_child_guard'

# The one question both deletion paths ask before removing a disk: does
# anything in the folder still name it as its parent? Failing closed is the
# whole contract — a candidate that cannot be READ might be a child, so the
# scan keeps the parent and hands the caller an unreadable list, never a
# confident zero. These pins hold the script that carries that contract.
class UnitVhdChildGuardTest < Minitest::Test
  def script
    Fog::Hyperv::Utils::VhdChildGuard.scan_half
  end

  def test_the_extension_list_covers_every_checkpoint_shape
    Fog::Hyperv::Utils::VhdChildGuard::EXTENSIONS.each do |ext|
      assert_includes script, "'#{ext}'", "the filter must name #{ext} as its own literal"
    end
    # The quoted form alone pins the token: '.avhd' is not a substring of '.avhdx'.
    assert_includes script, "'.avhd'", 'checkpoint disks (.avhd) are children too'
  end

  def test_every_read_that_can_refuse_is_stop_raised_and_counted
    assert_includes script, 'Get-ChildItem -LiteralPath $fogDir -File -ErrorAction Stop'
    assert_includes script, 'Get-VHD -Path ([Management.Automation.WildcardPattern]::Escape($fogFile.FullName)) -ErrorAction Stop',
                    'a bracketed candidate name (vm[1].vhdx) is a wildcard class to the -Path binder ' \
                    'unless it is escaped first'
    refute_includes script, 'SilentlyContinue',
                    'a swallowed read error would count an unreadable child as no child'
    assert_equal 2, script.scan('catch {').size, 'both the listing and each disk read are guarded'
    assert_includes script, "$fogUnread += ('folder listing failed: ' + $_.Exception.Message)"
    assert_includes script, '$fogUnread += $fogFile.FullName',
                    'a disk that refuses Get-VHD is kept evidence, not skipped'
  end

  def test_the_target_never_scans_itself
    skip = script.index('if ($fogFile.FullName -eq $fogTargetNorm) { continue }')

    refute_nil skip, 'the target would otherwise match its own ParentPath on shared-storage shapes'
    assert_operator skip, :<, script.index('Get-VHD'),
                    'the skip runs before any read of the candidate'
  end

  def test_the_shared_variable_contract_is_named
    assert_includes script, '$fogKids = @()'
    assert_includes script, '$fogUnread = @()'
    assert_includes script, '$fogDir'
    assert_includes script, '$fogTarget'
    assert_includes script, 'if ($fogParent -eq $fogTargetNorm) { $fogKids += $fogFile.FullName }'
  end

  # The child test compares spellings, not just paths: a parent reported
  # with the verbatim prefix, or a target carrying it, must still meet.
  # A disk that answers no parent is not a child — and never compared.
  # Both sides canonicalize through GetFullPath AFTER the verbatim prefix
  # strip: .. and redundant separators resolve before the comparison, so a
  # differently-spelled path cannot fail open past an -eq.
  def test_both_sides_are_normalized_before_the_child_comparison
    # The PS literal the guard normalizes with: the verbatim prefix spelled
    # as a regex — five backslashes, a question mark, two.
    prefix_regex = "'^#{'\\' * 5}?#{'\\' * 2}'"

    assert_includes script,
                    "$fogTargetNorm = [System.IO.Path]::GetFullPath(($fogTarget -replace #{prefix_regex}, ''))",
                    'the target is canonicalized once, before the walk'
    assert_includes script,
                    "$fogParent = [System.IO.Path]::GetFullPath(($fogVhd.ParentPath -replace #{prefix_regex}, ''))",
                    'the reported parent is canonicalized before it meets the target'
    assert_includes script, 'if ($fogVhd.ParentPath) {',
                    'a disk with no parent answers no child'
    assert_equal 2, script.scan('-replace').size, 'exactly the target and the reported parent are normalized'
    assert_equal 2, script.scan('[System.IO.Path]::GetFullPath(').size, 'both sides of the comparison canonicalize'
    refute_match(/ParentPath -eq \$fogTarget/, script,
                 'the raw exact-equality compare is gone: it fails open on a prefixed spelling')
  end
end
