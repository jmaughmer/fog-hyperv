# frozen_string_literal: true

class Fog::Hyperv::Compute
  # Security settings for a generation 2 (UEFI) VM
  #
  # @see https://learn.microsoft.com/en-us/windows/win32/hyperv_v2/msvm-securitysettingdata WMI definitions
  class Security < Fog::Hyperv::Model
    # @!attribute tpm_enabled
    #   @return [Boolean] if a vTPM is enabled for the VM
    attribute :tpm_enabled, type: :boolean
    # @!attribute [r] ksd_enabled
    #   @return [Boolean] if a key storage device is enabled for the VM
    attribute :ksd_enabled, type: :boolean
    # @!attribute [r] shielded
    #   @return [Boolean] if the VM is shielded
    attribute :shielded, type: :boolean
    # @!attribute encrypt_state_and_vm_migration_traffic
    #   @return [Boolean] if VM state and migration traffic should be encrypted
    attribute :encrypt_state_and_vm_migration_traffic, type: :boolean
    # @!attribute virtualization_based_security_opt_out
    #   @return [Boolean] if virtualization-based securty should be opted out of for the VM
    attribute :virtualization_based_security_opt_out, type: :boolean
    # @!attribute [r] bind_to_host_tpm
    #   @return [Boolean] if the VM is bound to the host TPM
    attribute :bind_to_host_tpm, type: :boolean

    # @!attribute [r] vm
    #   @return [Server] the VM this security configuration is attached to
    has_one :vm, :servers

    # A Security is persisted exactly when its VM is. The @old snapshot in
    # Model#initialize keys off persisted?, and update's old.tpm_enabled
    # diff compares against that anchor.
    def identity
      @vm&.id
    end

    # @!attribute [r] key_protector
    # @return [Array<Integer>, nil] the key protector encryption key as a byte array
    # @see change_key_protector
    def key_protector
      requires :vm

      @key_protector ||= begin
        value = service.get_vm_key_protector(
          computer_name: vm.computer_name,
          vm_id: vm.id
        )
        # Get-VMKeyProtector answers the protector bytes DIRECTLY (a bare byte
        # array, not a {Value:...} object); indexing [:value] blindly crashed on
        # the raw form. Keep the hash form only as a fallback for a wrapping host.
        value = value[:value] if value.is_a?(Hash)
        value = nil if value == [0, 0, 0, 4]
        value
      end
    end

    # Change the key protector for a VM
    # @param protector [:new, :local, :last, Array<Integer>] the key protector to set.
    #   +:new+/+:local+ will generate a new host-local encryption key,
    #   +:last+ will restore the last successfully used encryption key, or the
    #   byte array +key_protector+ answers — Set-VMKeyProtector's parameter is
    #   +<Byte[]>, and a binary String cannot survive Fog::JSON.encode.
    # @return [true] when the protector was set
    # @note a VM key protector can not be removed once set, only changed
    def change_key_protector(protector)
      requires :vm

      if protector.is_a?(String)
        raise ArgumentError,
              'a String protector cannot survive Fog::JSON.encode: pass the byte array ' \
              'key_protector returns'
      end

      protector = case protector
                  when :new, :local
                    { new_local_key_protector: true }
                  when :last
                    { restore_last_known_good_key_protector: true }
                  else
                    { key_protector: protector }
                  end

      service.set_vm_key_protector(
        computer_name: vm.computer_name,
        vm_id: vm.id,

        **protector
      )
      @key_protector = nil
      true
    end

    def update
      requires :vm

      if tpm_enabled != old.tpm_enabled
        meth = tpm_enabled ? :enable_vm_tpm : :disable_vm_tpm
        # Name the node the way set_vm_security does — the cmdlets run where
        # the VM lives, not wherever this client points — and re-anchor the
        # snapshot so a TPM-only save leaves dirty? false.
        service.public_send(meth, vm_id: vm.id, computer_name: old.vm.computer_name)
        old.tpm_enabled = tpm_enabled
      end

      changes = {
        encrypt_state_and_vm_migration_traffic: changed!(:encrypt_state_and_vm_migration_traffic),
        virtualization_based_security_opt_out: changed!(:virtualization_based_security_opt_out)
      }.compact
      return self unless changes.any?

      merge_attributes(
        service.set_vm_security(
          computer_name: old.vm.computer_name,
          vm_id: old.vm.id,

          **changes,

          _return_fields: self.class.attributes
        )
      )
    end

    def reload
      requires :vm

      data = service.get_vm_security(
        computer_name: vm.computer_name,
        vm_id: vm.id,

        _return_fields: self.class.attributes
      )
      return unless data

      merge_attributes(data)
    end

    private

    def merge_attributes(attributes = {})
      # The caller's hash is the caller's: normalize nil and dup before the
      # association anchor below.
      attributes = (attributes || {}).dup
      attributes[:vm] ||= @vm

      super
    end
  end
end
