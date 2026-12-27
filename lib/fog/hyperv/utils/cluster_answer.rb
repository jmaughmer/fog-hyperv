# frozen_string_literal: true

module Fog
  module Hyperv
    module Utils
      # What every clustered read and write shares: the decoding of its one JSON
      # object, and the checks that a cluster group is the role of one machine.
      module ClusterAnswer
        module_function

        # The object a cluster script printed. Silence, other output and an answer without
        # the name of the cluster are errors, never an empty result.
        def decode!(stdout, what, error = Fog::Hyperv::Errors::RoleReadUninterpretable)
          payload = Fog::Hyperv.decode_json_body!(stdout, what, error_class: error, shape: :object)
          return payload unless payload[:cluster_name].to_s.strip.empty?

          raise error, "#{what} came back without the answering cluster name, so the answer " \
                       'cannot be attributed to any cluster'
        end

        # PowerShell that sets $group to the one role in $groups, or throws. +id+ is a
        # PowerShell expression; the script must hold ClusterRole::VM_ID_HELPER.
        def one_role_checks(id, purpose:, verb:)
          <<~PS.chomp
            if ($groups.Count -ne 1) { throw ('the role read answered ' + $groups.Count + ' groups for one machine id; exactly one is required to #{purpose}') }
            $group = $groups[0]
            if ($group.GroupType -ne 'VirtualMachine') { throw 'the matched cluster group is not a virtual machine role; refusing to #{verb} it' }
            $resolvedId = Get-FogHypervGroupVmId $group
            if ($resolvedId -eq '') { throw 'the matched cluster group carries no machine id at all; refusing to #{verb} it' }
            if ($resolvedId -ine #{id}) { throw 'the matched cluster group carries a different machine id than the one asked about; refusing to #{verb} it' }
          PS
        end
      end
    end
  end
end
