# frozen_string_literal: true

class Fog::Hyperv::Compute
  # A virtual machine made a clustered role: it fails over with the cluster
  # instead of dying with the node it started on. Read-only, like Cluster.
  class ClusterVirtualMachineRole < Fog::Hyperv::Model
    # The role group's name; hosts spell it bare or as "Virtual Machine <name>".
    identity :name

    # The role's fields as the cmdlet reports them; the readers below interpret
    # the sentinel-bearing and three-state ones — notably preferred_node_names,
    # where [] is "any node may own" and nil is "owner list unreadable".
    attribute :state, type: :integer
    attribute :owner_node
    attribute :group_type
    attribute :virtual_machine_id
    attribute :vm_id
    attribute :priority, type: :integer
    attribute :auto_failback_type, type: :integer
    attribute :failback_window_start, type: :integer
    attribute :failback_window_end, type: :integer
    attribute :preferred_node_names

    # What the cluster answers for both window ends when no failback window is set.
    FAILBACK_WINDOW_DISABLED = 4_294_967_295

    # @return [String] the machine's name, without the "Virtual Machine " prefix
    def vm_name
      name.to_s.sub(/\AVirtual Machine /, '')
    end

    # @return [String,nil] the machine GUID, under whichever spelling arrived
    def vm_id
      attributes[:vm_id] || attributes[:virtual_machine_id]
    end

    # @return [true,false,nil] nil when the role never reported the property
    def auto_failback
      type = attributes[:auto_failback_type]
      type.nil? ? nil : !type.to_i.zero?
    end

    # @return [Array(Integer,Integer),nil] [start, end]; nil when absent or the
    # cluster answered the disabled sentinel
    def failback_window
      start_value = attributes[:failback_window_start]
      end_value = attributes[:failback_window_end]
      return nil if start_value.nil? || end_value.nil?
      return nil if start_value.to_i == FAILBACK_WINDOW_DISABLED || end_value.to_i == FAILBACK_WINDOW_DISABLED

      [start_value, end_value]
    end
  end
end
