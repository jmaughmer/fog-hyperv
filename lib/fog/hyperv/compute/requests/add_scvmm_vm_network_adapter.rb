# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # rubocop:disable Metrics/ParameterLists -- the wire contract names every parameter
    # The SCVMM NIC add: New-SCVirtualNetworkAdapter on the probe's VM set,
    # carrying only the named fabric parameters. The pool allocations are the
    # POST-create coupling — Grant-SCMACAddress / Grant-SCIPAddress target an
    # ALREADY-CREATED adapter, never an add parameter.
    # @param id [String] the VMId or SCVMM ID of the machine
    # @return [Hash] the created adapter row
    def add_scvmm_vm_network_adapter(id:, vm_network: nil, vm_subnet: nil,
                                     logical_network: nil, port_classification: nil, vlans_enabled: nil,
                                     vlan_id: nil, mac_address: nil, mac_address_type: nil, scvmm_id: nil)
      Fog::Hyperv::Utils::ScvmmDevices.scvmm_nic_execute(
        action: 'add', id: id, scvmm_id: scvmm_id,
        vm_network: vm_network, vm_subnet: vm_subnet, logical_network: logical_network,
        port_classification: port_classification, vlans_enabled: vlans_enabled, vlan_id: vlan_id,
        mac_address: mac_address, mac_address_type: mac_address_type
      ) { |body| run_scvmm_script(body) }
    end
    # rubocop:enable Metrics/ParameterLists
  end

  class Mock
    def add_scvmm_vm_network_adapter(**args)
      requires args, :id

      Fog::Hyperv::Utils::Scvmm.adapter_row(handle_mock_response(_method: 'add_scvmm_vm_network_adapter'))
    end
  end
end
