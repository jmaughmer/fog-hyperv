# frozen_string_literal: true

require 'test_helper'
require 'json'
require 'fog/hyperv/utils/scvmm'

# The live-captured SCVMM fixtures are the mock's source of truth (ADR 0003
# §11.4). test/recapture/ guards their wire shape against the server; this guards
# the committed files themselves — well-formed, contract-shaped, and carrying no
# real lab identifier — with no lab in sight, so a stale or leaked fixture fails
# here before it can ride a green suite run.
class UnitScvmmFixtureFidelityTest < Minitest::Test
  FIXTURE_DIR = File.expand_path(
    '../../../lib/fog/hyperv/compute/requests/mock_files', __dir__
  ).freeze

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
    assert_match(%r{\A[A-Za-z]:\\ClusterStorage\\}, csv['name'],
                 'csvs name the full mount path, not a bare volume')
    assert_kind_of Integer, fabric['clusters'].first['VirtualizationPlatform'],
                     'the cluster platform is the enum integer the server answers'
  end

  def test_no_captured_fixture_leaks_a_real_identifier
    %w[get_scvmm_fabric.json get_scvmm_server_info.json].each do |name|
      all_strings(fixture(name)).each do |value|
        value.scan(DOTTED_HOST_RE) do |host|
          domain = host.split('.').last(2).join('.')
          assert_includes PLACEHOLDER_DOMAINS, domain,
                          "#{name} carries a non-placeholder domain: #{host}"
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
