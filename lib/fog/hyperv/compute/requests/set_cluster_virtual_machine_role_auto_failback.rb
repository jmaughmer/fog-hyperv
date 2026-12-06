# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # Set automatic failback on a clustered virtual machine's role group.
    # @param auto_failback [true,false] exactly one of the two states
    # @return [true] when the cluster took the setting and the fresh read-back agreed;
    #   raises RolePropertyWriteRefused, or ClusterRoleNotFound when not clustered.
    def set_cluster_virtual_machine_role_auto_failback(id:, auto_failback:, computer_name: nil)
      Fog::Hyperv::Utils::ClusterRole.validate_role_identifier!(id, __method__)
      Fog::Hyperv::Utils::ClusterRoleFailback.validate_failback_flag!(auto_failback)

      script = Fog::Hyperv::Utils::ClusterRoleFailback.build_failback_script(id: id, enabled: auto_failback)
      out = run_cmd(script, _skip_json: true, _target_computer: computer_name)
      Fog::Hyperv::Utils::ClusterRoleFailback.parse_failback_write(out.stdout, wanted: auto_failback ? 1 : 0)
    end
  end

  class Mock
    # Same guards; a fixture machine with a role answers true, one without raises ClusterRoleNotFound.
    def set_cluster_virtual_machine_role_auto_failback(id:, auto_failback:, **_options)
      Fog::Hyperv::Utils::ClusterRole.validate_role_identifier!(id, __method__)
      Fog::Hyperv::Utils::ClusterRoleFailback.validate_failback_flag!(auto_failback)

      roles = handle_mock_response(_method: 'get_cluster_virtual_machine_role')
      match = roles.find { |role| role[:virtual_machine_id].to_s.casecmp(id.to_s).zero? }
      unless match
        raise Fog::Hyperv::Errors::ClusterRoleNotFound,
              'the machine has no clustered role, so there is no high-availability setting to change'
      end

      true
    end
  end
end
