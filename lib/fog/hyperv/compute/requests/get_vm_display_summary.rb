# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/display_summary'

    GUID_SHAPE = /\A\h{8}(?:-\h{4}){3}-\h{12}\z/

    # Read everything the VM display page shows in one shell: the firmware
    # branch for the machine's generation, its network adapters, its hard
    # drives, and the VHD behind every drive path. One shell replaces one
    # shell per section plus one per disk, which on a WAN link was the
    # difference between a page and a page load you watched happen.
    #
    #   get_vm_display_summary(vm_id: '1c51c4ee-...', computer_name: 'hv-node2')
    #   # => { firmware: [{ secure_boot: 'On', ... }],
    #          network_adapters: [{ name: ..., mac_address: ... }, ...],
    #          hard_drives: [{ id: ..., path: ... }, ...],
    #          vhds: [{ path: ..., size: ... }, ...] }
    #
    # A section that failed its read rides as nil — the caller's lazy reads
    # stay live for exactly that section, including a drive path the host
    # would not open as a VHD. A machine that is not there, a drive leg that
    # failed, and an unreadable answer all raise.
    #
    # No Mock of its own, like the boot-order reads: the display page falls
    # back to the lazy path on a fog that has no batch answer.
    def get_vm_display_summary(vm_id:, bios: false, computer_name: nil)
      vm_id = vm_id.to_s
      raise ArgumentError, 'vm_id must be a GUID' unless vm_id.match?(GUID_SHAPE)

      script = Fog::Hyperv::Utils::DisplaySummary.build_script(
        vm_id: vm_id,
        firmware_command: bios ? 'Get-VMBios' : 'Get-VMFirmware',
        firmware_fields: projection_fields(bios ? Fog::Hyperv::Compute::Bios : Fog::Hyperv::Compute::Firmware),
        adapter_fields: projection_fields(Fog::Hyperv::Compute::NetworkAdapter, minus: %i[vlan_setting]),
        drive_fields: projection_fields(Fog::Hyperv::Compute::HardDrive),
        vhd_fields: projection_fields(Fog::Hyperv::Compute::Vhd)
      )
      out = run_cmd script, _skip_json: true, _target_computer: computer_name
      Fog::Hyperv::Utils::DisplaySummary.decode(out)
    end

    private

    # The same field lists the lazy per-attribute reads project, so the batch
    # answers each section field-for-field as the individual request does:
    # the collections drop the non-wire knobs and the adapter's nested VLAN
    # setting, the firmware reads take the model's attributes whole.
    def projection_fields(klass, minus: [])
      klass.attributes - Fog::Hyperv::NON_WIRE_ATTRIBUTES - minus
    end
  end
end
