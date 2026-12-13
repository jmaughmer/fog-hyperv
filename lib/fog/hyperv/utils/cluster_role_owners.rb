# frozen_string_literal: true

require 'fog/json'

module Fog
  module Hyperv
    module Utils
      # The preferred-owners WRITE surface: the list gate ([] is the explicit
      # unrestricted state), the Set-ClusterOwnerNode script that proves itself
      # by a fresh owner read, and the verdict reader. The triple
      # identification and the group-vm-id helper are the role read's own —
      # ClusterRole owns them, this rides them.
      module ClusterRoleOwners
        module_function

        # Accept the preferred-owner write list: nil refused, explicit [] is the unset state.
        # Names pass the gem host-shape rule; duplicates refused.
        def validate_owner_nodes!(value, request)
          unless value.is_a?(Array)
            raise ArgumentError,
                  "owner_nodes must be an Array of node names; this is a write, and #{value.inspect} " \
                  'cannot say whether the cluster should restrict the owners, clear the list, or ' \
                  'leave it alone — an explicit [] means "no restriction"'
          end

          names = value.map { |name| Fog::Hyperv::Utils::HostInput.validate_host_input!(name, request) }
          doubled = names.map(&:downcase).tally.select { |_name, count| count > 1 }.keys
          unless doubled.empty?
            raise ArgumentError,
                  "owner_nodes names the same node more than once (#{doubled.join(', ')} matched " \
                  'case-insensitively); the cluster keeps one entry per node, so list each node once'
          end

          names
        end

        # Build the preferred-owners-write shell: Set-ClusterOwnerNode after triple identification,
        # proved by re-reading Get-ClusterOwnerNode. The set comparison stays inside the if parens.
        # Every name rides PsQuote as a whole single-quoted literal — the gate's host-shape
        # validation is the first line, the quoting is the line that cannot be bypassed.
        def build_owner_nodes_script(id:, owner_nodes:)
          id = Fog::Hyperv::Utils::ClusterRole.validate_role_identifier!(id, __method__)
          names = validate_owner_nodes!(owner_nodes, __method__)
          quoted_names = names.map { |name| Fog::Hyperv::Utils::PsQuote.quote(name) }
          owners_literal = quoted_names.empty? ? "''" : "@(#{quoted_names.join(',')})"
          wanted_literal = quoted_names.join(', ')

          <<~SCRIPT
            & {
              $WarningPreference = 'SilentlyContinue'
              #{Fog::Hyperv::Utils::ClusterRole::VM_ID_HELPER}
              $cluster = Get-Cluster
              $wanted = @(#{wanted_literal})
              $answer = [ordered]@{ clusterName = [string]$cluster.Name; result = ''; error = ''; wanted = $wanted; actual = $null }
              try {
                $groups = @(Get-ClusterGroup -VMId ([guid]'#{id}'))
                if ($groups.Count -ne 1) { throw ('the role read answered ' + $groups.Count + ' groups for one machine id; exactly one is required to set its preferred owners') }
                $group = $groups[0]
                if ($group.GroupType -ne 'VirtualMachine') { throw 'the matched cluster group is not a virtual machine role; refusing to configure it' }
                $resolvedId = Get-FogHypervGroupVmId $group
                if ($resolvedId -eq '') { throw 'the matched cluster group carries no machine id at all; refusing to configure it' }
                if ($resolvedId -ine '#{id}') { throw 'the matched cluster group carries a different machine id than the one asked about; refusing to configure it' }
                try {
                  Set-ClusterOwnerNode -Group $group -Owners #{owners_literal}
                  $readback = @(Get-ClusterOwnerNode -Group $group | ForEach-Object { @($_.OwnerNodes) | ForEach-Object { [string]$_.Name } })
                  $answer['actual'] = $readback
                  # Failover priority IS the list's order: a sorted comparison
                  # would call a reordered list agreement, the defect this replaces.
                  $fogGot = (@($readback | ForEach-Object { $_.ToLowerInvariant() }) -join '|')
                  $fogWant = (@($wanted | ForEach-Object { $_.ToLowerInvariant() }) -join '|')
                  $answer['result'] = if ($fogGot -eq $fogWant) { 'applied' } else { 'refused' }
                } catch {
                  $answer['result'] = 'refused'
                  $answer['error'] = $_.Exception.Message
                }
              } catch {
                $fullyQualifiedErrorId = [string]$_.FullyQualifiedErrorId
                if ($fullyQualifiedErrorId -like 'PSArgument*') { $answer['result'] = 'no-role' } else { throw }
              }
              ConvertTo-Json -Compress -Depth 4 -InputObject $answer
            }
          SCRIPT
        end

        # Read the preferred-owners verdict: true only on 'applied' whose fresh read-back names
        # exactly the wanted set — case-insensitive, ORDER-sensitive: priority is the list's order.
        # rubocop:disable-next Metrics/MethodLength -- one branch per stated verdict word
        def parse_owner_nodes_write(stdout, wanted:)
          text = stdout.to_s.strip
          if text.empty?
            raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                  'the preferred-owners write succeeded and printed nothing; the script always prints ' \
                  'its verdict, so silence is not a readable outcome'
          end

          payload = begin
            Fog::Hyperv.uncamelize(Fog::JSON.decode(text))
          rescue StandardError => e
            raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                  "the preferred-owners write did not answer with the JSON object this request defines (#{e.class})"
          end
          unless payload.is_a?(Hash)
            raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                  "the preferred-owners write answered #{payload.class} where the script emits a single object"
          end
          if payload[:cluster_name].to_s.empty?
            raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                  'the preferred-owners write came back without the answering cluster name, so the answer ' \
                  'cannot be attributed to any cluster'
          end

          case payload[:result].to_s
          when 'applied'
            actual = payload[:actual]
            if actual.nil?
              raise Fog::Hyperv::Errors::RolePropertyWriteRefused,
                    'the preferred-owners write answered applied but its owner read-back did not answer ' \
                    'at all; unknown owners are not agreement'
            end

            actual_set = Fog::Hyperv.wrap_rows(actual).map { |name| name.to_s.downcase }
            wanted_set = Fog::Hyperv.wrap_rows(wanted).map { |name| name.to_s.downcase }
            unless actual_set == wanted_set
              raise Fog::Hyperv::Errors::RolePropertyWriteRefused,
                    'the preferred-owners write answered applied but the fresh read-back does not name ' \
                    'the nodes in the order that was asked for'
            end

            true
          when 'refused'
            detail = payload[:error].to_s
            detail = 'the fresh read-back did not name the set that was asked for' if detail.empty?
            raise Fog::Hyperv::Errors::RolePropertyWriteRefused,
                  "the cluster refused the preferred-owners setting (#{detail})"
          when 'no-role'
            raise Fog::Hyperv::Errors::ClusterRoleNotFound,
                  'the machine has no clustered role, so there are no preferred owners to set'
          else
            raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                  "the preferred-owners write answered a verdict this contract does not define (#{payload[:result].inspect})"
          end
        end
      end
    end
  end
end
