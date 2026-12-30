# frozen_string_literal: true

class Fog::Hyperv::Compute
  # The SCVMM attributes of an adapter: VM network, subnet, logical switch, port classification
  # and address pools. Required from the class body of NetworkAdapter.
  class NetworkAdapter
    # @!attribute [r] scvmm_id
    #   @return [String,nil] the SCVMM database ID of the machine
    attribute :scvmm_id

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
    #   @return [String,nil] the SCVMM VM subnet of the adapter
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

  # Creates, updates, reloads and destroys an adapter through SCVMM. An address from a pool is not granted
  # here; finish_scvmm_vm and edit_scvmm_vm_devices do that.
  module NetworkAdapterScvmm
    def scvmm_create
      requires_one :vm_id, :scvmm_id

      row = service.add_scvmm_vm_network_adapter(
        id: scvmm_machine_id,
        vm_network: vm_network_id,
        vm_subnet: vm_subnet_id,
        port_classification: port_classification_id,
        vlans_enabled: vlan_enabled,
        vlan_id: vlan_id,
        mac_address: (mac_address unless mac_address == NetworkAdapter::NIC_FALLBACK_MAC),
        mac_address_type: mac_address_type,
        scvmm_id: vm_scvmm_id
      )
      merge_attributes(row)
      self
    end

    def scvmm_update
      requires :id
      requires_one :vm_id, :scvmm_id

      changes = scvmm_dirty_changes
      return self if changes.empty?

      row = service.set_scvmm_vm_network_adapter(
        id: scvmm_machine_id, network_adapter_id: id, scvmm_id: vm_scvmm_id, **changes
      )
      merge_attributes(row)
    end

    def scvmm_destroy
      requires :id
      requires_one :vm_id, :scvmm_id

      service.remove_vm_network_adapter(
        computer_name: computer_name,
        vm_id: scvmm_machine_id,
        id: id,
        management_os: is_management_os,
        scvmm_id: vm_scvmm_id
      )
      true
    end

    # Only the attributes that changed since the last read. The all-zero MAC address is a
    # placeholder, so it is never written.
    def scvmm_dirty_changes
      changes = {}
      changes[:vm_network] = vm_network_id if changed?(:vm_network_id)
      changes[:vm_subnet] = vm_subnet_id if changed?(:vm_subnet_id)
      changes[:port_classification] = port_classification_id if changed?(:port_classification_id)
      changes[:vlans_enabled] = vlan_enabled if changed?(:vlan_enabled)
      changes[:vlan_id] = vlan_id if changed?(:vlan_id)
      changes[:mac_address] = mac_address if changed?(:mac_address) && mac_address != NetworkAdapter::NIC_FALLBACK_MAC
      changes[:mac_address_type] = mac_address_type if changed?(:mac_address_type)
      changes
    end

    # Reads the adapter from the display summary of the machine. A failed read keeps the model as
    # it is, so that a page still renders.
    def scvmm_reload
      requires :id
      return self if scvmm_machine_id.to_s.strip.empty?

      reply = begin
        service.get_scvmm_vm_display_summary(id: scvmm_machine_id, scvmm_id: vm_scvmm_id)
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

    # The machine id accepted by SCVMM, preferring the Hyper-V id when placed.
    def scvmm_machine_id
      vm_id.to_s.strip.empty? ? vm_scvmm_id : vm_id
    end

    # The SCVMM id of the machine, when it is known. With it SCVMM does not read every machine.
    def vm_scvmm_id
      return scvmm_id unless scvmm_id.to_s.strip.empty?

      @vm&.scvmm_id
    end
  end
end
