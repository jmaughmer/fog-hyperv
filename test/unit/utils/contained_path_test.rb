# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/utils/contained_path'

# ContainedPath decides the one question a file delete in a
# caller-configured directory cannot ask the remote cmdlet — "is this location
# inside the scope the operator's setting allows". The predicate is tested on its
# own because it is a pure function over two strings and every interesting case
# of it (case folding, separator equivalence, a sibling whose name merely starts
# like the root, a `..` nobody resolved) is a comparison, not a wire behaviour.
class UnitContainedPathTest < Minitest::Test
  ROOT = 'C:\ClusterStorage\Volume1\foreman-bootdisk'

  # --- the predicate ---------------------------------------------------------

  def test_a_path_directly_inside_the_root_is_contained
    assert Fog::Hyperv::Utils::ContainedPath.contained?("#{ROOT}\\a.iso", ROOT)
  end

  def test_the_root_contains_itself
    assert Fog::Hyperv::Utils::ContainedPath.contained?(ROOT, ROOT)
  end

  # NTFS folds case in a comparison, so a store configured with a different case
  # than the path was built with is still the same directory.
  def test_case_makes_no_difference
    assert Fog::Hyperv::Utils::ContainedPath.contained?("#{ROOT.upcase}\\A.ISO", ROOT.downcase)
  end

  # NTFS honours '/' as a separator. A comparison that looked only at '\' would
  # call C:/ClusterStorage/Volume1/foreman-bootdisk/a.iso outside a root written
  # with backslashes, and the reverse would call it inside when it is not.
  def test_a_separator_makes_no_difference_either_way
    assert Fog::Hyperv::Utils::ContainedPath.contained?("#{ROOT.tr('\\', '/')}\\a.iso", ROOT)
    assert Fog::Hyperv::Utils::ContainedPath.contained?("#{ROOT}\\a.iso", ROOT.tr('\\', '/'))
  end

  def test_a_trailing_separator_on_either_side_makes_no_difference
    assert Fog::Hyperv::Utils::ContainedPath.contained?("#{ROOT}\\a.iso", "#{ROOT}\\")
    assert Fog::Hyperv::Utils::ContainedPath.contained?("#{ROOT}\\", ROOT)
  end

  # The prefix rule without a boundary is the bug this exists to avoid:
  # foreman-bootdisk-old is a sibling, not a child, and a delete allowed there is
  # a delete outside the store.
  def test_a_sibling_whose_name_starts_like_the_root_is_not_contained
    refute Fog::Hyperv::Utils::ContainedPath.contained?("#{ROOT}-old\\a.iso", ROOT)
  end

  def test_a_parent_is_not_contained
    refute Fog::Hyperv::Utils::ContainedPath.contained?('C:\ClusterStorage\Volume1', ROOT)
  end

  def test_a_drive_root_contains_any_path_on_that_drive
    assert Fog::Hyperv::Utils::ContainedPath.contained?('C:\VMs\a.iso', 'C:\\')
    refute Fog::Hyperv::Utils::ContainedPath.contained?('D:\VMs\a.iso', 'C:\\')
  end

  def test_a_unc_share_behaves_like_a_drive_letter
    assert Fog::Hyperv::Utils::ContainedPath.contained?('\\node1\bootdisk\a.iso', '\\node1\bootdisk')
    refute Fog::Hyperv::Utils::ContainedPath.contained?('\\node1\bootdisk-old\a.iso', '\\node1\bootdisk')
  end

  # Nothing here resolves a link or a `..`, because nothing here knows the host's
  # file system. An unresolved `..` is a location the comparison cannot vouch for,
  # so the answer is "not contained" — refused, not guessed.
  def test_an_unresolved_traversal_is_not_contained
    refute Fog::Hyperv::Utils::ContainedPath.contained?("#{ROOT}\\..\\a.iso", ROOT)
    refute Fog::Hyperv::Utils::ContainedPath.contained?("#{ROOT}\\a.iso", "#{ROOT}\\..")
  end

  def test_nothing_is_contained_in_nothing
    refute Fog::Hyperv::Utils::ContainedPath.contained?(nil, ROOT)
    refute Fog::Hyperv::Utils::ContainedPath.contained?("#{ROOT}\\a.iso", nil)
    refute Fog::Hyperv::Utils::ContainedPath.contained?(['C:\a.iso'], ROOT)
  end

  # --- the refusal -----------------------------------------------------------

  def test_the_validator_returns_the_path_it_was_given
    assert_equal "#{ROOT}\\a.iso", Fog::Hyperv::Utils::ContainedPath.validate_contained!("#{ROOT}\\a.iso", ROOT, 'req')
  end

  def test_the_refusal_names_both_sides
    error = assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) do
      Fog::Hyperv::Utils::ContainedPath.validate_contained!('C:\VMs\a.iso', ROOT, 'remove_files')
    end

    # The path refused, the root it is refused against, and the request that
    # refused: an operator reading this in a Foreman task trace has to be able to
    # tell which setting to fix without opening the gem.
    ['C:\VMs\a.iso', ROOT, 'remove_files'].each do |named|
      assert_includes error.message, named
    end
  end

  def test_a_relative_or_drive_relative_path_is_refused
    assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) do
      Fog::Hyperv::Utils::ContainedPath.validate_contained_path!('bootdisk\a.iso', 'req')
    end
    assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) do
      Fog::Hyperv::Utils::ContainedPath.validate_contained_path!('C:bootdisk\a.iso', 'req')
    end
  end

  # The single quote is the one character outside the Foreman side's SAFE_PATH
  # that this side accepts: NTFS allows it in a name and the script escapes it by
  # doubling, so refusing it here would make a legal file name unreachable.
  def test_a_single_quote_is_accepted_where_every_other_quoting_character_is_not
    assert_equal "#{ROOT}\\it's.iso", Fog::Hyperv::Utils::ContainedPath.validate_contained_path!("#{ROOT}\\it's.iso", 'req')

    ['"', '$', '`', ';', '|', '<', '>', "\t"].each do |ch|
      assert_raises Fog::Hyperv::Errors::InvalidDestructivePath do
        Fog::Hyperv::Utils::ContainedPath.validate_contained_path!("#{ROOT}\\a#{ch}b.iso", 'req')
      end
    end
  end

  # NTFS keeps alternate data streams behind a colon in the name: a.iso:marker
  # is a STREAM of a.iso, so a delete that answers success pulled the stream and
  # left the file the containment check licensed standing. The colon is legal
  # only as the drive prefix — and not at all in a UNC location, whose names
  # carry no colon.
  def test_a_colon_survives_only_as_the_drive_prefix
    assert_equal "#{ROOT}\\a.iso", Fog::Hyperv::Utils::ContainedPath.validate_contained_path!("#{ROOT}\\a.iso", 'req')

    [
      "#{ROOT}\\a.iso:marker",
      "#{ROOT}\\s:ecret\\a.iso",
      '\\\\node1\\share:x\\a.iso'
    ].each do |bad|
      error = assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) do
        Fog::Hyperv::Utils::ContainedPath.validate_contained_path!(bad, 'req')
      end
      assert_includes error.message, 'data stream', "the refusal says WHY the colon is refused: #{bad}"
    end
  end

  # Names carrying ( ) + , @ are ordinary files NTFS allows; refusing them here
  # made legal names unreachable, and none of them carries PowerShell meaning
  # outside a subexpression, which needs the $ that stays refused (above).
  def test_ordinary_ntfs_name_characters_are_accepted
    ['(final)', 'a+b', 'unit,test', 'mail@host.iso', 'ISO (2026, big)+1 @site'].each do |name|
      assert_equal "#{ROOT}\\#{name}",
                   Fog::Hyperv::Utils::ContainedPath.validate_contained_path!("#{ROOT}\\#{name}", 'req')
    end
  end

  # --- the script ------------------------------------------------------------

  def test_the_script_revalidates_so_no_caller_can_reach_the_literal_unchecked
    assert_raises Fog::Hyperv::Errors::InvalidDestructivePath do
      Fog::Hyperv::Utils::ContainedPath.build_files_removal_script(["#{ROOT}\\a[1].iso"])
    end
  end

  def test_the_removal_script_checks_ancestors_for_reparse_points
    script = Fog::Hyperv::Utils::ContainedPath.build_files_removal_script(
      ["#{ROOT}\\a.iso"], roots: [ROOT]
    )

    assert_includes script, '(Get-Item -LiteralPath $fogReparse -Force).Attributes -band [IO.FileAttributes]::ReparsePoint'
    assert_includes script, 'remove_files refuses: destination or parent directory is a reparse point'
    assert_operator script.index('[IO.FileAttributes]::ReparsePoint'), :<, script.index('Remove-Item -LiteralPath $p -Force')
  end

  def test_a_bare_drive_root_is_not_a_file_destination
    assert_raises Fog::Hyperv::Errors::InvalidDestructivePath do
      Fog::Hyperv::Utils::ContainedPath.validate_contained_path!('C:\\', 'req')
    end
  end
end
