# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The connection test of SCVMM mode: the VMM server answers its name and version.
    # @return [Hash] name, product_version, and the fqdn the connection names
    def get_scvmm_server_info # rubocop:disable Naming/AccessorMethodName -- requests are named after the cmdlet
      run_scvmm_script(Fog::Hyperv::Utils::Scvmm.server_info_body(server: hyperv_scvmm_server), retryable: true)
    end
  end
end
