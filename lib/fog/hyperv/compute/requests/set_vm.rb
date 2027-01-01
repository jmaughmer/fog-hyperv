# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def set_vm(id:, computer_name: nil, expose_virtualization_extensions: nil, **options)
      commands = []
      commands << ['$VM | Set-VM', { passthru: true, **options }] if options.any?
      unless expose_virtualization_extensions.nil?
        value = expose_virtualization_extensions ? '$true' : '$false'
        commands << ["$null = $VM | Set-VMProcessor -ExposeVirtualizationExtensions #{value}", {}]
      end
      commands << ['$VM', {}] if options.empty?

      run_vm_cmdlist(id, *commands, target_computer: computer_name)
    end
  end
end
