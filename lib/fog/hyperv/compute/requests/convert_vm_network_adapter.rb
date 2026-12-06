# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/nic_convert'

    # Replace one legacy network adapter with a synthetic one in ONE shell.
    # The identity contract: a materialized static MAC rides across, an
    # unmaterialized one stays dynamic for the host flow to pin later; the
    # switch, VLAN, and non-default guard settings carry across. The machine
    # must be Off — Hyper-V will not take a legacy adapter off a running one —
    # and a refused convert has changed nothing. An already synthetic adapter
    # answers as itself without touching the machine.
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
          ['$FogResult', { _return_fields: Fog::Hyperv::Compute::NetworkAdapter.attributes - %i[vlan_setting] }]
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
