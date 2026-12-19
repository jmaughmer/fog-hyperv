# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # rubocop:disable Metrics/ParameterLists -- the wire contract names every parameter
    # The SCVMM NIC edit: Set-SCVirtualNetworkAdapter on the resolved
    # adapter — the explicit-static-MAC path the probe records
    # (-MACAddressType Static + -MACAddress) rides here — and the answer is
    # the re-read row, so the caller merges what SCVMM now vouches for.
    # Set- carries NO logical-switch parameter (measured: 55 parameters), and
    # neither does the ADD verb — the switch is create-time only (the JobGroup
    # spine); an edit never rebinds it.
    # @param id [String] the VMId or SCVMM ID of the machine
    # @param network_adapter_id [String] the adapter's SCVMM GUID
    # @return [Hash] the adapter row after the edit
    def set_scvmm_vm_network_adapter(id:, network_adapter_id:, vm_network: nil, vm_subnet: nil,
                                     logical_network: nil, port_classification: nil,
                                     vlans_enabled: nil, vlan_id: nil,
                                     mac_address: nil, mac_address_type: nil, scvmm_id: nil)
      scvmm = Fog::Hyperv::Utils::Scvmm
      parts = scvmm.nic_param_parts(
        vm_network: vm_network, vm_subnet: vm_subnet, logical_network: logical_network,
        port_classification: port_classification, vlans_enabled: vlans_enabled, vlan_id: vlan_id,
        mac_address: mac_address, mac_address_type: mac_address_type
      )
      body = <<~PS
        #{scvmm.require_vm_snippet(id: id, scvmm_id: scvmm_id)}
        #{scvmm.require_adapter_snippet(id: network_adapter_id)}
        #{scvmm.nic_object_resolutions({ vm_network: vm_network, vm_subnet: vm_subnet,
                                         logical_network: logical_network, port_classification: port_classification })}
        #{scvmm_nic_write(parts, network_adapter_id)}
        $fogOut = [PSCustomObject]@{ network_adapter = $fogNic | Select-Object #{scvmm::SCVMM_ADAPTER_FIELDS} }
        Fog-ScvmmJson $fogOut
      PS
      Fog::Hyperv::Utils::Scvmm.adapter_row(run_scvmm_script(body)[:network_adapter])
    end

    private

    # The write leg: no parts, no write — the resolved adapter IS the
    # answer. A write captures the object the cmdlet returns instead of
    # re-resolving the adapter with a second full scan; the re-resolve is the
    # fallback for a cmdlet that answers nothing.
    def scvmm_nic_write(parts, adapter_id)
      return '' if parts.empty?

      <<~PS
        $fogSetNic = $fogNic | Set-SCVirtualNetworkAdapter #{parts.join(' ')}
        if ($null -eq $fogSetNic) {
          #{Fog::Hyperv::Utils::Scvmm.require_adapter_snippet(id: adapter_id).strip}
        }
        else {
          $fogNic = $fogSetNic
        }
      PS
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
