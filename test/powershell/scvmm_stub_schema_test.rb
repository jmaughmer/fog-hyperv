# frozen_string_literal: true

require 'test_helper'
require 'fog/hyperv/compute/requests/get_scvmm_fabric'
require 'fog/hyperv/compute/requests/get_scvmm_vm_network_adapters'
require 'fog/hyperv/utils/scvmm_finish'

# Guards against SCVMM 2025 object-shape drift that unit stubs previously masked:
#   - VirtualNetworkAdapter objects returned by Get-SCVirtualNetworkAdapter lack VMId/VM properties.
#   - MAC address pools scoped to All Hosts list only the parent group in HostGroups.
#   - Get-SCVMHost carries HyperVVersion/VirtualizationPlatform/Attestation* for TPM gating.
class UnitScvmmStubSchemaTest < Minitest::Test
  SCVMM_SOURCES = Dir[
    File.expand_path('../../lib/fog/hyperv/compute/requests/*scvmm*.rb', __dir__),
    File.expand_path('../../lib/fog/hyperv/utils/scvmm*.rb', __dir__)
  ].freeze

  def test_adapter_reads_never_assume_nonexistent_vm_id_property_on_virtual_network_adapter
    source = File.read(File.expand_path('../../lib/fog/hyperv/compute/requests/get_scvmm_vm_network_adapters.rb',
                                        __dir__))

    refute_includes source, 'Get-SCVirtualNetworkAdapter -VMMServer $script:FogVmmServer -All',
                    'Get-SCVirtualNetworkAdapter -All lacks VMId/VM properties on SCVMM 2025'
    assert_includes source, 'Get-SCVirtualMachine -VMMServer $script:FogVmmServer'
    assert_includes source, 'VirtualNetworkAdapters'
    assert_includes source, 'IsNullOrWhiteSpace($_.MACAddress)'
  end

  def test_scvmm_finish_walks_parent_host_group_for_inherited_mac_pools
    script = Fog::Hyperv::Utils::ScvmmFinish.scvmm_finish_default_pool(
      default_mac_pool: nil,
      host_group: '22222222-2222-2222-2222-222222222222'
    )

    assert_includes script, 'ParentHostGroup',
                    'default MAC pool resolution must walk ParentHostGroup for pools scoped to All Hosts'
    assert_operator script.index('Get-SCMACAddressPool'), :<, script.index('Get-SCVMHostGroup'),
                    'direct pool match must run before querying Get-SCVMHostGroup'
  end

  def test_scvmm_fabric_hosts_project_live_verified_tpm_capability_fields
    assert_includes Fog::Hyperv::Compute::SCVMM_SECTION_FIELDS[:hosts], 'HyperVVersion'

    source = File.read(File.expand_path('../../lib/fog/hyperv/compute/requests/get_scvmm_fabric.rb', __dir__))

    %w[VirtualizationPlatform AttestationState AttestationStatus].each do |field|
      assert_includes source, "n='#{field}'", "Get-SCVMHost projection must include #{field}"
    end
  end

  def test_scvmm_sources_exist
    refute_empty SCVMM_SOURCES
  end
end
