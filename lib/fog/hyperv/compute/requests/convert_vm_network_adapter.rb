# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # Replaces a legacy adapter with a synthetic one in one shell. Keeps a static MAC address,
    # the switch, the VLAN and changed guard settings. The machine must be off; a refused
    # convert changes nothing, and a synthetic adapter is returned as it is.
    #
    # @return [Hash] the adapter row in get_vm_network_adapter's shape, read
    #   by the same pipeline.
    def convert_vm_network_adapter(vm_id:, id:, computer_name: nil, switch_name: nil)
      # The compound takes an adapter off and puts a synthetic one in its
      # place: a retry of a half-landed convert is not a safe operation.
      row = run_cmdlist(
        [
          ['$VM = Get-VM', { id: vm_id }],
          [Fog::Hyperv::Utils::NicConvert.build_script(id: id, switch_name: switch_name), {}],
          ['$FogResult', { _return_fields: Fog::Hyperv::Compute::NetworkAdapter.wire_attributes }]
        ],
        target_computer: computer_name,
        retryable: false
      )
      row = [row].flatten.compact.first
      raise Fog::Errors::NotFound, 'convert_vm_network_adapter: the host answered no adapter row' if row.nil?

      row
    end
  end

  # No Mock: the compound's script branches cannot be answered honestly by a fixture.
end
