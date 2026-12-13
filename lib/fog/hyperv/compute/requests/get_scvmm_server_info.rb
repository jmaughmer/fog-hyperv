# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The SCVMM-mode connection probe: connectivity plus the product version
    # of the VMM management server the cached connection holds. The SCVMM
    # server runs no Hyper-V WMI, so this is what valid? asks in SCVMM mode.
    # One shell; the mock answers it from the fixture with no Mock method of
    # its own (the method_missing path).
    # @return [Hash] name, product_version, and the fqdn the connection names
    def get_scvmm_server_info # rubocop:disable Naming/AccessorMethodName -- the contract names the probe; get_ rides the request surface
      run_scvmm_script(Fog::Hyperv::Utils::Scvmm.server_info_body(server: hyperv_scvmm_server), retryable: true)
    end
  end
end
