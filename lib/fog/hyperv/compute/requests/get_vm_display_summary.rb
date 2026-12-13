# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/cluster_capacity'

    #   get_vm_display_summary(vm_id: '1c51c4ee-...', computer_name: 'node2')
    # Reads firmware, network adapters, hard drives, their VHDs, each adapter's
    # VLAN setting, and the Gen 2 security row in one shell; a failed section
    # rides as nil, a missing machine raises. No Mock: the display page falls
    # back to the lazy reads.
    def get_vm_display_summary(vm_id:, bios: false, computer_name: nil)
      vm_id = vm_id.to_s
      raise ArgumentError, 'vm_id must be a GUID' unless vm_id.match?(Fog::Hyperv::Utils::ClusterCapacity::GUID_SHAPE)

      script = Fog::Hyperv::Utils::DisplaySummary.build_script(
        vm_id: vm_id,
        firmware_command: bios ? 'Get-VMBios' : 'Get-VMFirmware',
        firmware_fields: projection_fields(bios ? Fog::Hyperv::Compute::Bios : Fog::Hyperv::Compute::Firmware),
        adapter_fields: projection_fields(Fog::Hyperv::Compute::NetworkAdapter),
        drive_fields: projection_fields(Fog::Hyperv::Compute::HardDrive),
        vhd_fields: projection_fields(Fog::Hyperv::Compute::Vhd),
        vlan_fields: projection_fields(Fog::Hyperv::Compute::NetworkAdapterVlan),
        security_fields: projection_fields(Fog::Hyperv::Compute::Security)
      )
      out = run_cmd script, _skip_json: true, _target_computer: computer_name
      Fog::Hyperv::Utils::DisplaySummary.decode(out)
    end

    private

    # Field lists matching the lazy per-attribute reads, minus the non-wire
    # knobs — a name that is not a host property must never ride a projection.
    def projection_fields(klass)
      klass.attributes - Fog::Hyperv::NON_WIRE_ATTRIBUTES
    end
  end
end
