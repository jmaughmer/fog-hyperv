# frozen_string_literal: true

require 'test_helper'

require 'fog/hyperv/utils/destructive_path'

# A path handed to a destructive cmdlet has to name one provable location.
# The published gem renders Remove-Item with -Path — wildcard semantics — so
# the fixed render here is -LiteralPath and every shape whose deletion scope
# cannot be pinned down is refused client-side, before any traffic. The pins
# state both halves: what one exact location looks like, and every shape that
# is not one (a list, the wildcards NTFS forbids, control characters, a
# relative path, a .. segment, a root, another machine's UNC share).
class UnitDestructivePathTest < Minitest::Test
  VALID = [
    'C:\VMs\web1\web1.vhdx',
    'C:\ClusterStorage\Volume1\web 10\disk 1.vhdx', # spaces are legal in names
    "C:\\VMs\\it's\\disk.vhdx",                     # apostrophes are legal too
    'C:\VMs\web[12]\disk.vhdx',                     # brackets bind literally under -LiteralPath
    'C:\VMs\web1]\web1.vhdx',                       # a lone bracket too — it is a name character
    'C:\VMs\web1\web1.vhdx.avhdx'                   # dots mid-name are legal
  ].freeze

  def validate(path, **opts)
    Fog::Hyperv::Utils::DestructivePath.validate_destructive_path!(path, 'remove_item', **opts)
  end

  def test_accepts_an_ordinary_path_and_returns_it
    VALID.each { |path| assert_equal path, validate(path) }
  end

  # UNC names another machine's share, so it rides only on the caller's own
  # claim that the share is this deployment's storage — ContainedPath's
  # contract, for instance, lives entirely on file servers.
  def test_a_unc_path_rides_only_on_the_opt_in
    path = '\\\\fileserver.example.com\\share\\web1\\web1.vhdx'

    assert_equal path, validate(path, allow_unc: true)
    assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) { validate(path) }
  end

  def test_a_device_path_is_not_a_share
    device = '\\\\.\\C:\\VMs\\web1\\web1.vhdx'

    assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) { validate(device, allow_unc: true) }
  end

  # A share root is a delete scope like a drive root: allow_unc admits the
  # share, not the emptiness of everything under it.
  def test_a_unc_share_root_is_refused_even_with_the_opt_in
    ['\\\\fileserver.example.com', '\\\\fileserver.example.com\\share', '\\\\fileserver.example.com\\share\\'].each do |root|
      assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) { validate(root, allow_unc: true) }
    end

    assert_equal '\\\\fileserver.example.com\\share\\web1\\web1.vhdx',
                 validate('\\\\fileserver.example.com\\share\\web1\\web1.vhdx', allow_unc: true),
                 'a file under the share still rides'
    assert_equal '\\\\fileserver.example.com\\share',
                 validate('\\\\fileserver.example.com\\share', root: true, allow_unc: true),
                 'the containment anchor is not a delete, and the exemption is the same for a share'
  end

  # A root as an ANCHOR (the containment question "what lives under here") is
  # a different question from a root as a delete scope. The anchor admits it.
  def test_a_root_rides_as_a_containment_anchor
    assert_equal 'C:\\', validate('C:\\', root: true)
    assert_equal 'C:\ClusterStorage\Volume1', validate('C:\ClusterStorage\Volume1', root: true)
    assert_equal 'C:\\ClusterStorage\Volume1', validate('C:\\ClusterStorage\Volume1', root: true)
  end

  def test_a_root_as_a_delete_scope_is_refused
    assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) { validate('C:\\') }
    assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) { validate('C:\\\\') }
    assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) do
      validate('C:\ClusterStorage\Volume1')
    end
  end

  def test_refuses_nothing_at_all
    [nil, '', '   '].each do |blank|
      error = assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) { validate(blank) }
      assert_includes error.message, 'remove_item'
    end
  end

  # The shape destroy used to send: the file plus a "#{path}.*" sibling glob.
  # A list is a scope, not a path, and the glob in it is exactly what this
  # refuses, so the old argument has to fail rather than be quietly honoured.
  def test_refuses_a_list_of_paths
    assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) do
      validate(['C:\VMs\web1\web1.vhdx', 'C:\VMs\web1\web1.vhdx.*'])
    end
  end

  # The characters -Path expands that NTFS forbids in names: such a path was
  # never one file. Brackets are NOT in this list — NTFS permits them, the
  # render is -LiteralPath, and refusing them only stopped a legal machine
  # name being deleted.
  def test_refuses_the_wildcard_characters_ntfs_forbids
    ['C:\VMs\web*\disk.vhdx', 'C:\VMs\web?.vhdx'].each do |path|
      error = assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) { validate(path) }
      assert_includes error.message, 'wildcard'
    end
  end

  # A newline or BEL inside a "path" is a payload, not a filename — the
  # classic shape of a value that was never a path at all.
  def test_refuses_control_characters
    ["C:\\VMs\\web\r\n.vhdx", "C:\\VMs\\web\u0007.vhdx"].each do |path|
      assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) { validate(path) }
    end
  end

  # A mixed-separator path is a value that was never a path for this host:
  # every canonicalization reads the separators differently, and the
  # comparisons a destructive delete makes on backslashes alone would not
  # see a forward slash at all. The refusal is the whole answer — no
  # normalization rides along.
  def test_refuses_a_forward_slash_anywhere
    ['C:/VMs/web1/disk.vhdx', 'C:\VMs/web1\disk.vhdx', 'C:\VMs\web1\disk.vhdx/'].each do |path|
      error = assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath, "#{path.inspect} must be refused") do
        validate(path)
      end
      assert_match(/forward slash/, error.message)
    end
  end

  # A relative path resolves against wherever the REMOTE shell stands, and
  # a .. segment names a directory that only exists after remote resolution
  # — a delete must name its target before the wire, not after.
  def test_refuses_relative_shapes
    ['VMs\web1\disk.vhdx', 'C:VMs\disk.vhdx', 'C:\VMs\..\web1\disk.vhdx', '.\web1\disk.vhdx'].each do |path|
      assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath, "#{path.inspect} must be refused") { validate(path) }
    end
  end

  def test_refuses_alternate_data_stream_colons
    ['C:\VMs\vm1\disk.vhdx:stream', '\\\\srv\share\disk.vhdx:ads'].each do |path|
      error = assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) { validate(path, allow_unc: true) }

      assert_includes error.message, 'alternate data stream'
    end
  end

  def test_refuses_a_path_that_is_not_a_string
    [123, :disk, { path: 'C:\VMs\web1.vhdx' }, true].each do |value|
      assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) { validate(value) }
    end
  end

  # The rule names the request that asked — a refused delete is debugged
  # from the log line, and "the request" identifies nothing.
  def test_the_refusal_names_the_request
    error = assert_raises(Fog::Hyperv::Errors::InvalidDestructivePath) do
      Fog::Hyperv::Utils::DestructivePath.validate_destructive_path!('C:\VMs\web*', 'vhd_destroy')
    end

    assert_includes error.message, 'vhd_destroy'
  end
end
