# frozen_string_literal: true

class Fog::Hyperv::Compute
  class NetworkAdapters < Fog::Hyperv::Collection
    model Fog::Hyperv::Compute::NetworkAdapter

    get_method :get_vm_network_adapter

    attribute :computer_name
    attribute :vm_id

    def get(identifier, **filters)
      # In SCVMM mode a bare adapter GUID is the identity the display summary
      # filters on; only the direct mode's combined microsoft:GUID\GUID shape
      # rides as before.
      guid_match = service&.scvmm? && identifier =~ /\A#{Fog::Hyperv::GUID}\z/i
      id = identifier if guid_match || identifier =~ /\Amicrosoft:#{Fog::Hyperv::GUID}\\#{Fog::Hyperv::GUID}\z/i
      name = identifier unless id

      id = nil if id && id.empty?
      name = nil if name && name.empty?

      raise ArgumentError, 'Must provide a name or combined GUID' if id.nil? && name.nil?

      super(name: name, _by_id: id, **filters)
    end

    protected

    def search_attributes
      super.merge(
        _return_fields: model.attributes
      )
    end
  end
end
