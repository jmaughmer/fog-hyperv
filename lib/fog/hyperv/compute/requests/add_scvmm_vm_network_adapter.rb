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
    def add_scvmm_vm_network_adapter(id:, vm_network: nil, vm_subnet: nil, logical_switch: nil,
                                     logical_network: nil, port_classification: nil, vlans_enabled: nil,
                                     vlan_id: nil, mac_address: nil, mac_address_type: nil)
      scvmm = Fog::Hyperv::Utils::Scvmm
      parts = scvmm.nic_param_parts(
        vm_network: vm_network, vm_subnet: vm_subnet, logical_switch: logical_switch,
        logical_network: logical_network, port_classification: port_classification,
        vlans_enabled: vlans_enabled, vlan_id: vlan_id,
        mac_address: mac_address, mac_address_type: mac_address_type
      )
      parts << '-Synthetic' # a Generation-2 machine refuses the default NIC type
      body = <<~PS
        #{scvmm.require_vm_snippet(id: id)}
        #{scvmm.nic_object_resolutions(vm_network: vm_network, vm_subnet: vm_subnet,
                                       logical_switch: logical_switch,
                                       logical_network: logical_network,
                                       port_classification: port_classification)}
        $fogNic = New-SCVirtualNetworkAdapter -VM $fogVM -VMMServer $script:FogVmmServer#{" #{parts.join(' ')}" unless parts.empty?}
        $fogOut = [PSCustomObject]@{ network_adapter = $fogNic | Select-Object #{scvmm::SCVMM_ADAPTER_FIELDS} }
        Fog-ScvmmJson $fogOut
      PS
      run_scvmm_script(body)[:network_adapter]
    end
    # rubocop:enable Metrics/ParameterLists
  end

  class Mock
    def add_scvmm_vm_network_adapter(**_args)
      handle_mock_response(_method: 'add_scvmm_vm_network_adapter')
    end
  end
end
