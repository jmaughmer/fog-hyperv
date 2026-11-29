# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/boot_order_attach'

    # Mount an ISO as the machine's boot DVD in ONE shell: find (or add) the
    # DVD drive, set its media, optionally switch the UEFI Secure Boot
    # template, and put the drive first in the boot order under the
    # capture/write-once/read-back/restore contract BootOrder renders. The
    # bootdisk seam used to ride five requests for this; every split between
    # them was a window where a dropped socket left a mounted ISO whose order
    # never moved, or the reverse. The generation branch and the promoted
    # entry live inside the script, so the caller needs no firmware read to
    # attach, and a Gen 1 VM rides the BIOS order's CD token instead.
    #
    # secure_boot_template is written only when passed (the caller decides —
    # it is the side that knows whether the machine reports Secure Boot), and
    # a template on a generation 1 VM is refused inside the script BEFORE the
    # media write, so a refused attach has changed nothing. Answers the new
    # order as BootOrder's position/boot_type/device_text/device_id/
    # firmware_path rows.
    def attach_vm_boot_dvd(vm_id:, path:, secure_boot_template: nil, computer_name: nil)
      raise ArgumentError, 'path must be a non-empty String' if path.nil? || path.to_s.strip.empty?

      out = run_cmdlist(
        [
          ['$VM = Get-VM', { id: vm_id }],
          [Fog::Hyperv::Utils::BootOrder.build_attach_script(path: path.to_s,
                                                             secure_boot_template: secure_boot_template), {}]
        ],
        skip_json: true,
        target_computer: computer_name
      )

      Fog::Hyperv::Utils::BootOrder.decode(out)
    end
  end

  # No Mock: the compound's contract lives in one rendered script whose
  # branches cannot be answered honestly by a fixture.
end
