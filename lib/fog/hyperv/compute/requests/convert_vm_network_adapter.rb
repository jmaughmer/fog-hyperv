# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/nic_convert'
    require 'fog/hyperv/utils/boot_order'

    # Replace one legacy network adapter with a synthetic one in ONE shell.
    # The identity contract: a materialized static MAC rides across, an
    # unmaterialized one stays dynamic for the host flow to pin later; the
    # switch carries across when the adapter had one or the caller names one.
    # The machine must be Off — Hyper-V will not take a legacy adapter off a
    # running one — and a refused convert has changed nothing. An already
    # synthetic adapter answers as itself without touching the machine.
    #
    # @return [Hash] the adapter behind the converted (or already synthetic)
    #   NIC in get_vm_network_adapter's row shape.
    def convert_vm_network_adapter(vm_id:, id:, computer_name: nil, switch_name: nil)
      out = run_cmdlist(
        [
          ['$VM = Get-VM', { id: vm_id }],
          [Fog::Hyperv::Utils::NicConvert.build_script(id: id, switch_name: switch_name), {}]
        ],
        skip_json: true,
        target_computer: computer_name
      )

      rows = Fog::Hyperv::Utils::BootOrder.decode(out)
      if rows.empty?
        raise Fog::Hyperv::Compute::NotFound, 'convert_vm_network_adapter: the host answered no adapter row'
      end

      rows.first
    end
  end

  # No Mock: the compound's script branches cannot be answered honestly by a fixture.
end
