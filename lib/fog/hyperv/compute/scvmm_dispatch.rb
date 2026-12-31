# frozen_string_literal: true

class Fog::Hyperv::Compute
  # An SCVMM client takes this module when it is created. It answers the request names that mean
  # the same in both modes, so the models call one name and never ask for the mode.
  module ScvmmDispatch
    # One script lists every SCVMM machine. A name or an id (of either kind) reads only that
    # machine; a miss answers nil.
    def get_vm(**options)
      id = options[:id].to_s
      name = options[:name].to_s
      return get_scvmm_vm if id.empty? && name.empty?

      row =
        begin
          id.empty? ? get_scvmm_vm(name: name) : get_scvmm_vm(id: id)
        rescue Fog::Errors::NotFound
          nil
        end
      return row if row && (name.empty? || row[:name].to_s.casecmp(name).zero?)

      nil
    end

    def start_vm(id:, scvmm_id: nil, **)
      start_scvmm_vm(id: id, scvmm_id: scvmm_id)
    end

    def stop_vm(id:, scvmm_id: nil, turn_off: false, **)
      stop_scvmm_vm(id: id, turn_off: turn_off, scvmm_id: scvmm_id)
    end

    # The :Reboot type goes through the operating system; without it the power is cut.
    def restart_vm(id:, scvmm_id: nil, type: nil, **)
      restart_scvmm_vm(id: id, scvmm_id: scvmm_id, **(type == :Reboot ? { graceful: true } : {}))
    end

    def remove_vm_network_adapter(vm_id:, id:, scvmm_id: nil, **)
      remove_scvmm_vm_network_adapter(id: vm_id, network_adapter_id: id, scvmm_id: scvmm_id)
    end
  end
end
