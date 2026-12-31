# frozen_string_literal: true

require 'test_helper'
require 'json'
require 'fog/hyperv/utils/scvmm'

# The live-captured SCVMM fixtures are the mock's source of truth.
# test/recapture/ guards their wire shape against the server; this guards
# the committed files themselves — well-formed, contract-shaped, and carrying no
# real lab identifier — with no lab in sight, so a stale or leaked fixture fails
# here before it can ride a green suite run.
class UnitScvmmFixtureFidelityTest < Minitest::Test
  FIXTURE_DIR = File.expand_path(
    '../../../lib/fog/hyperv/compute/requests/mock_files', __dir__
  ).freeze

  # The fixtures re-recorded from the live lab (the fabric pair and the
  # VM-level quartet through the scratch-VM lifecycle).
  CAPTURED_FIXTURES = %w[
    get_scvmm_fabric.json get_scvmm_server_info.json
    get_scvmm_vm.json get_scvmm_vm_display_summary.json
    add_scvmm_vm_network_adapter.json set_scvmm_vm_network_adapter.json
  ].freeze

  # The only domains a sanitized fixture may carry (RFC 2606 / 6761 placeholders).
  PLACEHOLDER_DOMAINS = %w[example.com example.net example.org].freeze
  # A dotted host whose final label is alphabetic — the shape a leaked FQDN has.
  DOTTED_HOST_RE = /(?:[A-Za-z0-9-]+\.)*[A-Za-z0-9-]+\.[A-Za-z]{2,}/

  def test_the_fabric_fixture_answers_every_contract_section_in_order
    assert_equal Fog::Hyperv::Utils::Scvmm::SECTIONS.map(&:to_s),
                 fixture('get_scvmm_fabric.json').keys
  end

  def test_the_server_info_fixture_carries_the_probe_identity
    info = fixture('get_scvmm_server_info.json')

    assert_equal %w[fqdn name product_version], info.keys.sort
    refute_empty info['name']
    refute_empty info['fqdn']
    refute_empty info['product_version']
  end

  def test_the_captured_fabric_carries_the_live_shape_the_fabrication_missed
    fabric = fixture('get_scvmm_fabric.json')
    csv = fabric['csvs'].first

    assert_equal %w[capacity cluster_name free_space name], csv.keys.sort
    assert_match(/\A[A-Za-z]:\\ClusterStorage\\/, csv['name'])
    # The projection [string]-casts the cluster enum, so the wire answers its
    # NAME, not the raw integer.
    assert_kind_of String, fabric['clusters'].first['VirtualizationPlatform']
  end

  # The listing fixture carries the one scratch machine at its two measured
  # identity states: the D3 async-window row (VMId null, pre-placement) first —
  # the honest live source for the stored-machine case — then the placed row.
  def test_the_captured_vm_listing_carries_the_d3_async_window_and_the_placed_row
    listing = fixture('get_scvmm_vm.json')
    async_row, placed_row = listing

    assert_equal 2, listing.size
    assert_nil async_row['VMId'], 'the async-window row answers no VMId until placement'
    assert_equal 'UnderCreation', async_row['Status']
    assert_equal placed_row['ID'], async_row['ID'], 'the one machine at both identity states'
    refute_nil placed_row['VMId']
    assert_equal 'PowerOff', placed_row['Status']
    assert_equal fixture('get_scvmm_vm_display_summary.json')['vm']['ID'], placed_row['ID'],
                 'the listing and the display summary answer the same machine'
  end

  # The measured wire shape the fabrication missed: the child rows spell their
  # identity ID (the cmdlet object's own casing), unbound fabric references
  # answer an empty object (PowerShell 5.1 renders an if-without-else null
  # that way), MACAddressType is an enum integer, and the adapter's own VMId is
  # null — the binding rides the -VM association.
  def test_the_captured_adapter_rows_carry_the_live_wire_spellings
    %w[add_scvmm_vm_network_adapter.json set_scvmm_vm_network_adapter.json].each do |name|
      adapter = fixture(name)

      assert_includes adapter.keys, 'ID'
      assert_includes adapter.keys, 'VLanEnabled'
      assert_includes adapter.keys, 'IPv4Addresses'
      assert_equal({}, adapter['VMSubnetId'], 'an unbound reference answers an empty object')
      assert_equal({}, adapter['LogicalSwitchId'])
      assert_kind_of Integer, adapter['MACAddressType']
      assert_nil adapter['VMId']
    end
  end

  def test_the_captured_display_summary_carries_the_compound_shape
    summary = fixture('get_scvmm_vm_display_summary.json')

    assert_equal %w[vm network_adapters hard_drives dvd_drives checkpoints_count], summary.keys
    assert_equal 1, summary['network_adapters'].size
    assert_equal 1, summary['hard_drives'].size
    assert_equal 1, summary['dvd_drives'].size
    assert_equal 0, summary['checkpoints_count']
    # The machine-name components inside the placement path resolve to the
    # machine's placeholder family; the template-named disk file survives.
    path = summary['hard_drives'].first['Path']

    assert_match(/VirtualMachines\\vm-1\\vm-1\.example\.com\\/, path,
                 'the placement path carries the machine placeholder family')
    assert_match(/\.vhd\z/, path, 'the template-named disk file survives sanitization')
  end

  def test_no_captured_fixture_leaks_a_real_identifier
    CAPTURED_FIXTURES.each do |name|
      all_strings(fixture(name)).each do |value|
        # A Windows path's final component is a file name (an extension, not a
        # domain); its directory components carry any FQDN.
        parts = value.include?('\\') ? value.split('\\') : [value]
        scope = parts.length > 1 ? parts[0..-2] : parts
        scope.each do |part|
          part.scan(DOTTED_HOST_RE) do |host|
            domain = host.split('.').last(2).join('.')

            assert_includes PLACEHOLDER_DOMAINS, domain, "#{name} leaks #{host}"
          end
        end
      end
    end
  end

  private

  def fixture(name)
    JSON.parse(File.read(File.join(FIXTURE_DIR, name)))
  end

  def all_strings(node)
    case node
    when Hash then node.each_value.flat_map { |value| all_strings(value) }
    when Array then node.flat_map { |value| all_strings(value) }
    when String then [node]
    else []
    end
  end
end
