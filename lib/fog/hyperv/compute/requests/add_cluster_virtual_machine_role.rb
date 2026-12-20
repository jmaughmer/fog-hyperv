# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # Makes a machine a clustered role, so it fails over with the cluster. Its storage must be
    # on a cluster shared volume. Runs on the node that owns the machine, so no credentials are
    # handed on.
    def add_cluster_virtual_machine_role(id:, computer_name: nil, **options)
      # Unlike the read, this cmdlet documents -VMId. Only the fields that confirm the add are
      # returned.
      run_cmd 'Add-ClusterVirtualMachineRole',
              _target_computer: computer_name,
              _retryable: false,
              _return_fields: %i[name owner_node state],
              vm_id: id,
              **options
    end
  end

  class Mock
    def add_cluster_virtual_machine_role(**_)
      true
    end
  end
end
