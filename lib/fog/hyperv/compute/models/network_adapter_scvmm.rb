# frozen_string_literal: true

class Fog::Hyperv::Compute
  # The SCVMM fabric attributes on the adapter, kept in their own file so the
  # model's body stays the direct-mode schema plus behaviour: an SCVMM-managed
  # machine's NIC is attached through VM Network / VM Subnet / Logical Switch /
  # Port Classification and its addresses come from MAC / Static IP pools —
  # the fabric's identity shapes, riding as plain attributes (the contract's
  # model dispatch paragraph). Required from NetworkAdapter's class body.
  class NetworkAdapter
    # @!attribute vm_network_id
    #   @return [String,nil] the SCVMM VM Network the adapter is attached to
    attribute :vm_network_id
    # @!attribute vm_network_name
    #   @return [String,nil] the VM Network's name
    attribute :vm_network_name
    # @!attribute [r] vm_network_isolation_type
    #   @return [String,nil] the VM Network's isolation type (a fabric fact)
    attribute :vm_network_isolation_type
    # @!attribute vm_subnet_id
    #   @return [String,nil] the SCVMM VM Subnet the adapter rides
    attribute :vm_subnet_id
    # @!attribute vm_subnet_name
    #   @return [String,nil] the VM Subnet's name
    attribute :vm_subnet_name
    # @!attribute logical_switch_id
    #   @return [String,nil] the SCVMM logical switch the adapter connects to
    attribute :logical_switch_id
    # @!attribute logical_switch_name
    #   @return [String,nil] the logical switch's name
    attribute :logical_switch_name
    # @!attribute port_classification_id
    #   @return [String,nil] the SCVMM port classification
    attribute :port_classification_id
    # @!attribute port_classification_name
    #   @return [String,nil] the port classification's name
    attribute :port_classification_name
    # @!attribute mac_address_type
    #   @return [String,nil] +Static+ or +Dynamic+ — the explicit-static-MAC path
    attribute :mac_address_type
    # @!attribute mac_address_pool_id
    #   @return [String,nil] the MAC address pool the adapter's MAC came from
    attribute :mac_address_pool_id
    # @!attribute ipv4_address_type
    #   @return [String,nil] the IPv4 address allocation type
    attribute :ipv4_address_type
    # @!attribute ipv4_address_pool_id
    #   @return [String,nil] the Static IP pool the IPv4 address came from
    attribute :ipv4_address_pool_id
    # @!attribute ipv4_addresses
    #   @return [Array<String>] the IPv4 addresses assigned to the adapter
    attribute :ipv4_addresses
    # @!attribute ipv6_address_type
    #   @return [String,nil] the IPv6 address allocation type
    attribute :ipv6_address_type
    # @!attribute ipv6_address_pool_id
    #   @return [String,nil] the Static IP pool the IPv6 address came from
    attribute :ipv6_address_pool_id
    # @!attribute ipv6_addresses
    #   @return [Array<String>] the IPv6 addresses assigned to the adapter
    attribute :ipv6_addresses
    # @!attribute vlan_enabled
    #   @return [Boolean,nil] whether the adapter carries a VLAN
    attribute :vlan_enabled, type: :boolean
    # @!attribute vlan_id
    #   @return [Integer,nil] the adapter's VLAN id
    attribute :vlan_id, type: :integer
  end

  # The SCVMM CRUD dispatch: the adapter's create/update/destroy route through
  # the contract's SCVMM NIC requests when the service is an SCVMM client, and
  # the direct path stays byte-identical. The pool grants are the POST-create
  # coupling the plugin's interface gates own — the dispatch never hides them.
  module NetworkAdapterScvmm
    def scvmm_create
      requires :vm_id

      row = service.add_scvmm_vm_network_adapter(
        id: vm_id,
        vm_network: vm_network_id,
        vm_subnet: vm_subnet_id,
        port_classification: port_classification_id,
        vlans_enabled: vlan_enabled,
        vlan_id: vlan_id,
        mac_address: mac_address,
        mac_address_type: mac_address_type
      )
      merge_attributes(row)
      self
    end

    def scvmm_update
      requires :id
      requires :vm_id

      changes = scvmm_dirty_changes
      return self if changes.empty?

      row = service.set_scvmm_vm_network_adapter(id: vm_id, network_adapter_id: id, **changes)
      merge_attributes(row)
    end

    # Only the attributes changed since the last read ride the wire — a
    # full-shape resend rewrites fabric refs the caller never touched, and
    # the all-zeros placeholder MAC is not a MAC worth writing.
    def scvmm_dirty_changes
      changes = {}
      changes[:vm_network] = vm_network_id if changed?(:vm_network_id)
      changes[:vm_subnet] = vm_subnet_id if changed?(:vm_subnet_id)
      changes[:port_classification] = port_classification_id if changed?(:port_classification_id)
      changes[:vlans_enabled] = vlan_enabled if changed?(:vlan_enabled)
      changes[:vlan_id] = vlan_id if changed?(:vlan_id)
      changes[:mac_address] = mac_address if changed?(:mac_address) && mac_address != NIC_FALLBACK_MAC
      changes[:mac_address_type] = mac_address_type if changed?(:mac_address_type)
      changes
    end

    # The SCVMM reload (B4.12(b)): the machine's display-summary adapter
    # section answers the row; the direct WMI read is not admitted to an
    # SCVMM client, and an unanswered read fails open to the model itself —
    # a page must never die on a reload.
    def scvmm_reload
      requires :id
      return self if vm_id.to_s.strip.empty?

      reply = begin
        service.get_scvmm_vm_display_summary(id: vm_id)
      rescue StandardError
        nil
      end
      return self if reply.nil?

      row = Fog::Hyperv.wrap_rows(reply[:network_adapters]).find do |adapter|
        adapter[:id].to_s.casecmp(id.to_s).zero?
      end
      merge_attributes(row) if row
      self
    end

    def scvmm_destroy
      requires :id
      requires :vm_id

      service.remove_scvmm_vm_network_adapter(id: vm_id, network_adapter_id: id)
      true
    end
  end
end
