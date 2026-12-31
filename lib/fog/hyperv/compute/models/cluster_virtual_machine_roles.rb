# frozen_string_literal: true

class Fog::Hyperv::Compute
  # The clustered virtual machine roles of the cluster the compute resource's endpoint
  # belongs to.
  class ClusterVirtualMachineRoles < Fog::Hyperv::Collection
    model Fog::Hyperv::Compute::ClusterVirtualMachineRole

    get_method :get_cluster_virtual_machine_role

    # Asks for one role by name or by vm_id. With neither filter the request would
    # read every role on the cluster and return somebody else's, so it is refused.
    def get(name = nil, **filters)
      filters = filters.merge(name: name) unless name.nil?
      # A nil or blank filter is not a filter: it would unfilter the query.
      filters = filters.reject { |_, v| v.nil? || v.to_s.strip.empty? }
      if filters.empty?
        raise ArgumentError,
              'cluster_virtual_machine_roles.get needs a role name or a vm_id: with neither it ' \
              'would read every role on the cluster and return somebody else\'s'
      end

      super(**filters)
    end
  end
end
