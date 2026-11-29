# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/cluster_role'

    # Take the clustered role away from a virtual machine, leaving its machine and
    # disks in place; do this before deleting the machine.
    #   remove_cluster_virtual_machine_role(id: 'e8f37f42-…', computer_name: 'node2')
    def remove_cluster_virtual_machine_role(id:, computer_name: nil, expected_node: nil, **_options)
      vm_id = Fog::Hyperv::Utils::ClusterRole.validate_role_identifier!(id, __method__)
      script = Fog::Hyperv::Utils::ClusterRole.build_removal_script(vm_id)

      out =
        if expected_node.nil? || expected_node.to_s.strip.empty? || (expected_node.is_a?(Array) && expected_node.empty?)
          run_cmd(script, _skip_json: true, _target_computer: computer_name)
        else
          guard = Fog::Hyperv::Utils::ClusterRole.build_node_identity_guard(expected_node)
          run_cmdlist([[guard, {}], [script, {}]], skip_json: true, target_computer: computer_name)
        end
      unless out.stdout.to_s.strip.empty?
        raise Fog::Hyperv::Errors::RoleReadUninterpretable,
              'the clustered role removal printed a result body; it emits none, so what came back ' \
              'is not the answer this request defines'
      end

      true
    end
  end

  class Mock
    # Fixtures stand in for the cluster's answer; the identifier guard runs here too,
    # and the target node is accepted and ignored.
    def remove_cluster_virtual_machine_role(id:, expected_node: nil, **_options)
      Fog::Hyperv::Utils::ClusterRole.validate_role_identifier!(id, __method__)
      unless expected_node.nil? || expected_node.to_s.strip.empty? || (expected_node.is_a?(Array) && expected_node.empty?)
        Fog::Hyperv::Utils::ClusterRole.build_node_identity_guard(expected_node)
      end
      true
    end
  end
end
