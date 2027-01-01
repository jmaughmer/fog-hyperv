# frozen_string_literal: true

require 'fog/hyperv/utils/cluster_capacity'
require 'fog/hyperv/utils/ps_quote'

module Fog
  module Hyperv
    module Utils
      # Shared guards for clustered-role requests: validate identifiers, classify the
      # cluster's error answers, and refuse any answer not tied to the machine asked about.
      module ClusterRole
        module_function

        # Chars banned from values interpolated into a quoted PowerShell string.
        FORBIDDEN_CHARS = /["'`$*?\[\]\p{Cntrl}\u{2018}-\u{201B}]/

        # Lower-cased FullyQualifiedErrorId prefixes meaning "your filter matched nothing".
        NOT_FOUND_PREFIXES = %w[psargument clusterobjectnotfound].freeze

        # True when a FullyQualifiedErrorId names a recognised "nothing matched" state; else unknown.
        def not_found_fqe?(fully_qualified_error_id)
          fqe = fully_qualified_error_id.to_s.strip
          return false unless fqe.downcase.include?('getclustergroupcommand')

          prefix = fqe.split(',', 2).first.to_s.strip.downcase
          NOT_FOUND_PREFIXES.include?(prefix)
        end

        # Extract the FullyQualifiedErrorId from a stderr record line; nil if absent.
        def extract_fqe(stderr)
          line = stderr.to_s.lines.map(&:strip).find { |l| l =~ /\A\+\s*FullyQualifiedErrorId\s*:/i }
          return nil unless line

          line.split(':', 2).last.strip
        end

        # Refuses options the role read cannot honour; returns the checked filters.
        def validate_read_filters!(options, request)
          unknown = options.keys.reject { |key| key.to_s.start_with?('_') || %i[vm_id name include_owners].include?(key) }
          unless unknown.empty?
            raise ArgumentError,
                  "#{request} cannot filter on #{unknown.join ', '}; it reads by " \
                  'vm_id or name, and a filter it cannot apply would widen the read to every role'
          end

          vm_id = validate_role_identifier!(options[:vm_id], request) unless options[:vm_id].nil?
          name = validate_role_name!(options[:name], request) unless options[:name].nil?
          [vm_id, name]
        end

        # Accept a canonical GUID and nothing else: nil/blank, the all-zero GUID, and
        # quote/wildcard chars are refused client-side.
        def validate_role_identifier!(value, request)
          id = value.to_s.strip
          if id.empty?
            raise Fog::Hyperv::Errors::InvalidRoleIdentifier,
                  "#{request} refuses an empty machine identifier: an id that fails to bind is not a " \
                  'filter that matches nothing, it is no filter at all'
          end

          unless id.match?(Fog::Hyperv::GUID_SHAPE)
            raise Fog::Hyperv::Errors::InvalidRoleIdentifier,
                  "#{request} requires a canonical GUID (8-4-4-4-12 hex digits) to identify the machine, " \
                  "and got something else (#{id.length} characters)"
          end

          if id.casecmp(Fog::Hyperv::EMPTY_GUID).zero?
            raise Fog::Hyperv::Errors::InvalidRoleIdentifier,
                  "#{request} refuses the all-zero GUID: PowerShell binds it as no filter at all, and " \
                  'Get-ClusterGroup -VMId then answers with every group on the cluster'
          end

          id
        end

        # Accept a cluster group name for the -Name arm: a quoting guard against
        # characters that would end/expand the literal or act as wildcards.
        def validate_role_name!(value, request)
          name = value.to_s.strip
          if name.empty?
            raise Fog::Hyperv::Errors::InvalidRoleIdentifier,
                  "#{request} refuses an empty group name: nothing was asked for, so nothing may be " \
                  'concluded about what is there'
          end

          if name.match?(FORBIDDEN_CHARS)
            raise Fog::Hyperv::Errors::InvalidRoleIdentifier,
                  "#{request} refuses a group name containing quote, backtick, dollar, wildcard, or " \
                  'control characters; look the role up by the machine GUID instead'
          end

          name
        end

        # Resolve a group's machine id; direct VmID is NULL on real VM-role groups, so
        # fall back to the VM resource's VMId cluster parameter.
        VM_ID_HELPER = <<~PS
          function Get-FogHypervGroupVmId {
            param ($group)
            $value = $group.VmID
            if ($null -eq $value) {
              $vmResource = @(@($group | Get-ClusterResource) | Where-Object { $_.ResourceType.Name -eq 'Virtual Machine' }) | Select-Object -First 1
              if ($null -ne $vmResource) { $value = (Get-ClusterParameter -InputObject $vmResource -Name VMId).Value }
            }
            [string]$value
          }
        PS

        # Unfiltered read's id source: cluster-wide enumeration of Virtual Machine resources by group.
        # One unhealthy resource's parameter read answers no id for it; it does
        # not abort the whole listing.
        BULK_VM_ID_MAP = <<~PS
          $fogVmId = @{}
          foreach ($fogRes in @(Get-ClusterResource | Where-Object { $_.ResourceType.Name -eq 'Virtual Machine' })) {
            try {
              $fogParam = Get-ClusterParameter -InputObject $fogRes -Name VMId
              if ($null -ne $fogParam) { $fogVmId[[string]$fogRes.OwnerGroup.Name] = [string]$fogParam.Value }
            } catch {
              # The resource keeps its place in the listing without a VM id.
            }
          }
        PS

        # Build the role-read shell: one JSON object pairing Get-Cluster's name with role rows.
        # Filtered reads resolve ids via VM_ID_HELPER; the unfiltered read uses BULK_VM_ID_MAP.
        # rubocop:disable-next Metrics/MethodLength -- the filter arms are one script template
        def build_read_script(vm_id: nil, name: nil, include_owners: true)
          filter =
            if vm_id
              vm_id = validate_role_identifier!(vm_id, __method__)
              "@(Get-ClusterGroup -VMId ([guid]'#{vm_id}'))"
            elsif name
              name = validate_role_name!(name, __method__)
              "@(Get-ClusterGroup -Name '#{Fog::Hyperv::Utils::PsQuote.escape(name)}')"
            end

          if filter
            preamble = VM_ID_HELPER
            id_source = '$vmIdText = Get-FogHypervGroupVmId $group'
            # A filtered read keeps other groups, so that the row check can name them.
            group_filter = ''
          else
            filter = '@(Get-ClusterGroup)'
            preamble = BULK_VM_ID_MAP
            id_source = '$vmIdText = if ($group.VmID) { [string]$group.VmID } else { [string]$fogVmId[[string]$group.Name] }'
            group_filter = "$groups = @($groups | Where-Object { $_.GroupType -eq 'VirtualMachine' })"
          end

          # include_owners: false skips one round trip per group and answers
          # null: owners that were not asked for are unknown, never "none".
          owner_read =
            if include_owners
              <<~PS
                $preferredOwners = $null
                try {
                  $preferredOwners = @(Get-ClusterOwnerNode -Group $group | ForEach-Object { @($_.OwnerNodes) | ForEach-Object { [string]$_.Name } })
                } catch {
                  $preferredOwners = $null
                }
              PS
            else
              '$preferredOwners = $null'
            end

          <<~SCRIPT
            & {
              $WarningPreference = 'SilentlyContinue'
              #{preamble}
              $cluster = Get-Cluster
              $answer = [ordered]@{ clusterName = [string]$cluster.Name; miss = ''; roles = @() }
              try {
                $groups = #{filter}
              } catch {
                $answer['miss'] = $_.FullyQualifiedErrorId
                $groups = @()
              }
              #{group_filter}
              $answer['roles'] = @(foreach ($group in $groups) {
                #{id_source}
                #{owner_read}
                [ordered]@{
                  name = [string]$group.Name
                  groupType = [string]$group.GroupType
                  virtualMachineId = $vmIdText
                  ownerNode = [string]$group.OwnerNode
                  state = $group.State
                  priority = $group.Priority
                  autoFailbackType = $group.AutoFailbackType
                  failbackWindowStart = $group.FailbackWindowStart
                  failbackWindowEnd = $group.FailbackWindowEnd
                  preferredNodeNames = $preferredOwners
                }
              })
              ConvertTo-Json -Compress -Depth 4 -InputObject $answer
            }
          SCRIPT
        end

        # Removes the role of the machine, for the teardown script, which also holds VM_ID_HELPER.
        # Checks that one VM role has this machine id, removes it, and reads it back to prove that
        # it is gone. -Name would read a name with brackets as a wildcard, so the group is passed
        # itself.
        def build_role_removal_body(vm_id)
          vm_id = validate_role_identifier!(vm_id, __method__)

          <<~PS
            $vmid = '#{vm_id}'
            $miss = ''
            try {
              $groups = @(Get-ClusterGroup -VMId ([guid]$vmid))
            } catch {
              $fullyQualifiedErrorId = [string]$_.FullyQualifiedErrorId
              if ($fullyQualifiedErrorId -like 'PSArgument*' -or
                  $fullyQualifiedErrorId -like 'ClusterObjectNotFound*') { $miss = 'PSArgument' } else { throw }
            }
            if ($miss -ne 'PSArgument') {
              #{Fog::Hyperv::Utils::ClusterAnswer.one_role_checks('$vmid', purpose: 'remove a role', verb: 'remove')}
              $null = Remove-ClusterGroup -InputObject $group -Force -RemoveResources
              try {
                $left = @(Get-ClusterGroup -VMId ([guid]$vmid))
              } catch {
                $fullyQualifiedErrorId = [string]$_.FullyQualifiedErrorId
                $proven = $fullyQualifiedErrorId -like 'PSArgument*' -or
                          $fullyQualifiedErrorId -like 'ClusterObjectNotFound*'
                if (-not $proven) { throw }
                $left = $null
              }
              if ($null -ne $left) {
                if ($left.Count -eq 0) { throw ('the role read-back answered no group without the expected miss error; the removal is not proven') }
                throw ('the clustered role is still present after the removal was issued')
              }
            }
          PS
        end

        # Turn the read script's stdout into role rows, refusing any answer not tied to the machine
        # asked about. Unfiltered reads keep only VirtualMachine groups; an owner read that failed
        # or was not asked for leaves preferredNodeNames nil (unknown, distinct from unset []).
        #
        # @param stdout [String] raw stdout of the read script
        # @param cluster_name [String,nil] expected cluster, if known
        # @param vm_id [String,nil] machine id the read was filtered by
        # @param name [String,nil] group name the read was filtered by
        # @return [Array<Hash>] role rows, :vm_id / :virtual_machine_id carrying the GUID
        def parse_role_read(stdout, cluster_name: nil, vm_id: nil, name: nil)
          payload = ClusterAnswer.decode!(stdout, 'the clustered role read')
          answer = payload[:cluster_name].to_s.strip
          if cluster_name && answer.casecmp(cluster_name).nonzero?
            raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                  'the clustered role read was answered by a different cluster than the one named'
          end

          miss = payload[:miss].to_s
          unless miss.empty?
            # Only recognised "nothing matched" prefixes may become an empty answer.
            return [] if not_found_fqe?(miss)

            raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                  "the clustered role read caught an error whose state is not in the recognised miss table (#{miss.split(',', 2).first})"
          end

          validate_role_rows!([payload[:roles]].flatten.compact, vm_id: vm_id, name: name)
        end

        # Check role rows against the question that produced them and return them with
        # the GUID mirrored under :virtual_machine_id (matching :vm_id).
        def validate_role_rows!(rows, vm_id: nil, name: nil)
          filtered = vm_id || name

          if filtered && rows.empty?
            raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                  'the clustered role read answered a filtered query with no rows and no miss, which is ' \
                  'not an answer this cmdlet gives; it must not be read as absence'
          end
          if filtered && rows.size > 1
            raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                  "the clustered role read answered #{rows.size} groups for one machine; one machine has " \
                  "at most one role, so the answer cannot be read as that machine's role"
          end

          rows = rows.select { |row| row[:group_type].to_s.casecmp('VirtualMachine').zero? } unless filtered

          rows.map do |row|
            row = row.dup

            if row[:group_type].to_s.casecmp('VirtualMachine').nonzero?
              raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                    "the clustered role read matched a #{row[:group_type]} group, not a virtual machine role"
            end

            # The read script emits the id under virtualMachineId; the row's
            # identity resolves from either name, from what it actually carries.
            row_id = row[:virtual_machine_id].to_s
            row_id = row[:vm_id].to_s if row_id.empty?

            if vm_id && row_id.empty?
              raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                    'the matched cluster group carries no machine id at all; refusing to read it as the ' \
                    'machine asked for'
            end
            if vm_id && row_id.casecmp(vm_id).nonzero?
              raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                    'the matched cluster group carries a different machine id than the one asked for'
            end
            if name && row[:name].to_s.casecmp(name).nonzero?
              raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                    'the matched cluster group is not the name that was asked for'
            end

            # Both public names carry the GUID on the returned row.
            row[:virtual_machine_id] = row_id unless row[:virtual_machine_id].to_s != '' || row_id.empty?
            row[:vm_id] = row_id unless row[:vm_id].to_s != '' || row_id.empty?
            row
          end
        end
      end
    end
  end
end
