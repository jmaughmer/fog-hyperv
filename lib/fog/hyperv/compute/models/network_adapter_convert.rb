# frozen_string_literal: true

class Fog::Hyperv::Compute
  # The legacy-to-synthetic convert compound's carried intent and its three
  # private steps, moved out of network_adapter.rb unchanged: one compound
  # shell replaces the adapter, the caller's pending writes survive the
  # answered row, and the re-anchor keeps dirty? honest. Required from
  # NetworkAdapter's class body — same class, same namespace, no behaviour.
  class NetworkAdapter
    # Writable fields the caller may have changed alongside is_legacy; the convert's
    # row re-anchors the baseline, so these are captured first and written back after.
    CONVERT_CARRIED_INTENT = %i[name mac_address dynamic_mac_address_enabled switch_name switch_id
                                mac_address_spoofing dhcp_guard router_guard allow_teaming].freeze

    private

    # One compound shell replaces the legacy adapter; the caller's pending writes
    # describe the adapter being CONFIGURED and survive the answered row.
    def convert_shape
      if is_legacy && old.is_legacy == false
        raise 'a synthetic network adapter cannot be converted to legacy; create a legacy adapter instead'
      end
      raise 'the management OS adapter has no legacy shape to convert' if is_management_os

      pending = CONVERT_CARRIED_INTENT.each_with_object({}) do |attr, acc|
        acc[attr] = attributes[attr] if changed?(attr)
      end
      previous_switch_id = old.switch_id if pending.key?(:switch_id)
      vlan_intent = associations[:vlan_setting]

      row = service.convert_vm_network_adapter(
        computer_name: old.computer_name,
        vm_id: old.vm_id,
        id: old.id,

        switch_name: pending[:switch_name]
      )
      merge_attributes(row)
      pending.each { |key, value| public_send(:"#{key}=", value) }
      # The merge re-anchored the baseline: settled fields read clean and
      # restored intent stays a change — except a switch_id the script could
      # not carry (it speaks SwitchName), which save_switch must still
      # connect by GUID after the convert.
      old.switch_id = previous_switch_id if pending.key?(:switch_id)
      # A dirty VLAN is the caller's intent for the new adapter (it saves against
      # parent_adapter.id); a clean one described the removed adapter and re-reads.
      if vlan_intent&.dirty?
        associations[:vlan_setting] = vlan_intent
      else
        associations.delete(:vlan_setting)
      end
      row
    end

    def build_changelist
      changes = {
        mac_address_spoofing: changed!(:mac_address_spoofing),
        dhcp_guard: changed!(:dhcp_guard),
        router_guard: changed!(:router_guard),
        allow_teaming: changed!(:allow_teaming)
      }.compact
      unless is_management_os
        if dynamic_mac_address_enabled
          changes[:dynamic_mac_address] = changed!(:dynamic_mac_address_enabled)
        elsif mac_address && mac_address != NIC_FALLBACK_MAC
          changes[:static_mac_address] = changed!(:mac_address)
          changes[:static_mac_address] ||= changed?(:dynamic_mac_address_enabled) ? mac_address : nil
        end
      end
      changes.compact
    end

    def save_switch
      selector = attributes.slice(:computer_name, :vm_id, :id).compact
      selector[:management_os] = true if is_management_os

      name = switch_name.to_s
      if changed?(:switch_name) && !changed?(:switch_id) && !name.empty?
        # A name-only edit still carries the OLD switch's id: only the changed
        # name identifies where the NIC should go, and connecting by the stale
        # id would silently ignore the edit.
        service.connect_vm_network_adapter(**selector, switch_name: switch_name)
        self.switch_id = nil
      elsif switch_id
        service.connect_vm_network_adapter(**selector, switch_id: switch_id)
      elsif !name.empty?
        service.connect_vm_network_adapter(**selector, switch_name: switch_name)
      else
        service.disconnect_vm_network_adapter(**selector)
      end
    end
  end
end
