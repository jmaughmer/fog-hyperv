# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/contained_path'

    # Mount an ISO as the machine's boot DVD in ONE shell: find (or add) the DVD
    # drive, set its media, optionally switch the UEFI Secure Boot template, and put
    # the drive first in the boot order. The media path passes the containment
    # checks before any wire. Answers the new order as BootOrder's rows.
    def attach_vm_boot_dvd(vm_id:, path:, secure_boot_template: nil, computer_name: nil)
      raise ArgumentError, 'path must be a non-empty String' if path.nil? || path.to_s.strip.empty?

      dest = Fog::Hyperv::Utils::ContainedPath.validate_contained_path!(path.to_s, 'the boot DVD media path')

      out = run_cmdlist(
        [
          ['$VM = Get-VM', { id: vm_id }],
          [Fog::Hyperv::Utils::BootOrder.build_attach_script(path: dest,
                                                             secure_boot_template: secure_boot_template), {}]
        ],
        skip_json: true,
        target_computer: computer_name
      )

      Fog::Hyperv::Utils::BootOrder.decode(out)
    end
  end

  # No Mock: the compound's script branches cannot be answered honestly by a fixture.
end
