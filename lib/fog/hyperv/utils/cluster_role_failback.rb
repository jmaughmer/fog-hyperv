# frozen_string_literal: true

require 'fog/json'

module Fog
  module Hyperv
    module Utils
      # The automatic-failback WRITE surface: the exact-Boolean gate, the
      # one-script write that proves itself by read-back, and the verdict
      # reader. The triple identification and the group-vm-id helper are the
      # role read's own — ClusterRole owns them, this rides them.
      module ClusterRoleFailback
        module_function

        # Refuse anything but exactly true/false before a failback write. Raises client-side.
        def validate_failback_flag!(value)
          return value if [true, false].include?(value)

          raise ArgumentError,
                "auto_failback must be exactly true or false; this is a write, and #{value.inspect} " \
                'cannot say which of the two the cluster should be set to'
        end

        # Build the failback-write shell: sets AutoFailbackType (0 off / 1 on) after the same triple
        # identification the removal demands, proves it by read-back, answers a JSON verdict.
        def build_failback_script(id:, enabled:)
          id = Fog::Hyperv::Utils::ClusterRole.validate_role_identifier!(id, __method__)
          wanted = enabled ? 1 : 0

          <<~SCRIPT
            & {
              $WarningPreference = 'SilentlyContinue'
              #{Fog::Hyperv::Utils::ClusterRole::VM_ID_HELPER}
              $cluster = Get-Cluster
              $answer = [ordered]@{ clusterName = [string]$cluster.Name; result = ''; error = ''; wanted = #{wanted}; actual = $null }
              try {
                $groups = @(Get-ClusterGroup -VMId ([guid]'#{id}'))
                #{Fog::Hyperv::Utils::ClusterAnswer.one_role_checks("'#{id}'", purpose: 'set its failback', verb: 'configure')}
                try {
                  $group.AutoFailbackType = #{wanted}
                  # The re-read rides the machine id, never the name: -Name binds a bracketed name as a wildcard.
                  $recheck = @(Get-ClusterGroup -VMId ([guid]'#{id}')) | Select-Object -First 1
                  $answer['actual'] = $recheck.AutoFailbackType
                  $answer['result'] = if ($null -ne $answer['actual'] -and $answer['actual'] -eq #{wanted}) { 'applied' } else { 'refused' }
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

        # Read the failback verdict: true only on 'applied' whose read-back equals wanted;
        # 'refused' / 'no-role' / uninterpretable each raise their own error.
        # rubocop:disable-next Metrics/MethodLength -- one branch per stated verdict word
        def parse_failback_write(stdout, wanted:)
          payload = Fog::Hyperv::Utils::ClusterAnswer.decode!(stdout, 'the clustered failback write')

          case payload[:result].to_s
          when 'applied'
            actual = payload[:actual]
            if actual.nil? || actual.to_i != wanted
              raise Fog::Hyperv::Errors::RolePropertyWriteRefused,
                    "the clustered failback write answered applied but the read-back said #{actual.inspect}, " \
                    "not the #{wanted} that was asked for"
            end
            true
          when 'refused'
            detail = payload[:error].to_s
            detail = "the read-back said #{payload[:actual].inspect}, not the #{wanted} that was asked for" if detail.empty?
            raise Fog::Hyperv::Errors::RolePropertyWriteRefused,
                  "the cluster refused the automatic-failback setting (#{detail})"
          when 'no-role'
            raise Fog::Hyperv::Errors::ClusterRoleNotFound,
                  'the machine has no clustered role, so there is no high-availability setting to change'
          else
            raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                  "the clustered failback write answered a verdict this contract does not define (#{payload[:result].inspect})"
          end
        end
      end
    end
  end
end
