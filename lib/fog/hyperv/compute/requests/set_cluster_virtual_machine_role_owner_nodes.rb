# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # Set the preferred owners of a clustered virtual machine's role group.
    # @param owner_nodes [Array<String>] nodes allowed to own the role; [] clears the restriction
    # @return [true] when the cluster took the setting and the fresh owner read-back agreed;
    #   raises RolePropertyWriteRefused, or ClusterRoleNotFound when not clustered.
    def set_cluster_virtual_machine_role_owner_nodes(id:, owner_nodes:, computer_name: nil)
      Fog::Hyperv::Utils::ClusterRole.validate_role_identifier!(id, __method__)
      names = Fog::Hyperv::Utils::ClusterRoleOwners.validate_owner_nodes!(owner_nodes, __method__)

      script = Fog::Hyperv::Utils::ClusterRoleOwners.build_owner_nodes_script(id: id, owner_nodes: names)
      out = run_cmd(script, _skip_json: true, _target_computer: computer_name)
      Fog::Hyperv::Utils::ClusterRoleOwners.parse_owner_nodes_write(out.stdout, wanted: names)
    end
  end

  class Mock
    # Same guards; a fixture machine with a role answers true (the clear too), one without raises ClusterRoleNotFound.
    def set_cluster_virtual_machine_role_owner_nodes(id:, owner_nodes:, **_options)
      Fog::Hyperv::Utils::ClusterRole.validate_role_identifier!(id, __method__)
      Fog::Hyperv::Utils::ClusterRoleOwners.validate_owner_nodes!(owner_nodes, __method__)

      roles = handle_mock_response(_method: 'get_cluster_virtual_machine_role')
      match = roles.find { |role| role[:virtual_machine_id].to_s.casecmp(id.to_s).zero? }
      unless match
        raise Fog::Hyperv::Errors::ClusterRoleNotFound,
              'the machine has no clustered role, so there are no preferred owners to set'
      end

      true
    end
  end
end
