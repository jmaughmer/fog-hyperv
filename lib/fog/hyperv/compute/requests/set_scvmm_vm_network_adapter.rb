# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # rubocop:disable Metrics/ParameterLists -- the wire contract names every parameter
    # Updates an SCVMM virtual network adapter and returns the re-read row.
    # Logical switch is create-time only and is not accepted on edit.
    # @param id [String] the VMId or SCVMM ID of the machine
    # @param network_adapter_id [String] the adapter's SCVMM GUID
    # @return [Hash] the adapter row after the edit
    def set_scvmm_vm_network_adapter(id:, network_adapter_id:, vm_network: nil, vm_subnet: nil,
                                     logical_network: nil, port_classification: nil,
                                     vlans_enabled: nil, vlan_id: nil,
                                     mac_address: nil, mac_address_type: nil, scvmm_id: nil)
      Fog::Hyperv::Utils::ScvmmDevices.scvmm_nic_execute(
        action: 'set', id: id, scvmm_id: scvmm_id, network_adapter_id: network_adapter_id,
        vm_network: vm_network, vm_subnet: vm_subnet, logical_network: logical_network,
        port_classification: port_classification, vlans_enabled: vlans_enabled, vlan_id: vlan_id,
        mac_address: mac_address, mac_address_type: mac_address_type
      ) { |body| run_scvmm_script(body) }
    end
    # rubocop:enable Metrics/ParameterLists
  end

  class Mock
    def set_scvmm_vm_network_adapter(**args)
      requires args, :id, :network_adapter_id

      Fog::Hyperv::Utils::Scvmm.adapter_row(handle_mock_response(_method: 'set_scvmm_vm_network_adapter'))
    end
  end
end
