# frozen_string_literal: true

class Fog::Hyperv::Compute
  # The UEFI security association, its memo, and the vTPM flag the page reads
  # through it — apart from the model body so the machine's attributes stay the
  # file they are. PREPENDED, not included: has_one :security class-evals its
  # getter onto the model, and only a prepended module stands above a class's own.
  module ServerSecurity
    # @!attribute [r] security
    # @return [Security,nil] UEFI security configuration, if #generation is +:UEFI+
    def security
      # A direct-mode read: in SCVMM mode the VMM server answers the machine.
      refuse_scvmm_mode! 'the UEFI security association'
      return unless persisted?

      requires :generation
      return unless generation == :UEFI
      return associations[:security] if associations[:security]

      security = service.get_vm_security(
        computer_name: computer_name,
        vm_id: vm_id,
        _return_fields: Fog::Hyperv::Compute::Security.attributes
      )
      return unless security.is_a? Hash

      associations[:security] ||= Fog::Hyperv::Compute::Security.new(
        **security,
        vm: self,
        service: @service,
        computer: @computer,
        cluster: @cluster
      )
    end

    # @!attribute tpm_enabled
    # @return [Boolean] if a vTPM is enabled on the VM, only available if #generation is +:UEFI+
    def tpm_enabled
      return attributes[:tpm_enabled] if service&.scvmm?

      security&.tpm_enabled
    end
  end
end
