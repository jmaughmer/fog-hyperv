# frozen_string_literal: true

# hygiene: size-exempt

require 'fog/json'
require 'fog/hyperv/utils/cluster_capacity'
require 'fog/hyperv/utils/ps_quote'

module Fog
  module Hyperv
    module Utils
      # Shared guards for clustered-role requests: validate identifiers, classify the
      # cluster's error answers, and refuse any answer not tied to the machine asked about.
      module ClusterRole
        module_function

        # All-zero GUID, assembled so no source line looks like a real machine id.
        EMPTY_GUID = ('0' * 32).insert(8, '-').insert(13, '-').insert(18, '-').insert(23, '-').freeze

        # Canonical GUID shape; no version check.
        GUID_SHAPE = ClusterCapacity::GUID_SHAPE

        # Chars banned from values interpolated into a quoted PowerShell string.
        FORBIDDEN_CHARS = /["'`$*?\[\]\p{Cntrl}\u{2018}-\u{201B}]/

        # Hostname shape a node-identity guard accepts; must match $env:COMPUTERNAME.
        NODE_NAME_SHAPE = /\A[A-Za-z0-9][A-Za-z0-9.-]{0,252}\z/

        # Longest NETBIOS name; a node's $env:COMPUTERNAME is its truncated form.
        NETBIOS_MAX_LENGTH = 15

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

        # Accept a canonical GUID and nothing else: nil/blank, the all-zero GUID, and
        # quote/wildcard chars are refused client-side.
        def validate_role_identifier!(value, request)
          id = value.to_s.strip
          if id.empty?
            raise Fog::Hyperv::Errors::InvalidRoleIdentifier,
                  "#{request} refuses an empty machine identifier: an id that fails to bind is not a " \
                  'filter that matches nothing, it is no filter at all'
          end

          unless id.match?(GUID_SHAPE)
            raise Fog::Hyperv::Errors::InvalidRoleIdentifier,
                  "#{request} requires a canonical GUID (8-4-4-4-12 hex digits) to identify the machine, " \
                  "and got something else (#{id.length} characters)"
          end

          if id.casecmp(EMPTY_GUID).zero?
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

        # Node-identity guard: one line refusing to run except on the named node. Each candidate
        # passes NODE_NAME_SHAPE and matches alongside its NETBIOS truncation.
        def build_node_identity_guard(expected_node)
          candidates = Array(expected_node).flat_map do |candidate|
            name = candidate.to_s.strip
            unless name.match?(NODE_NAME_SHAPE)
              raise ArgumentError,
                    "expected_node must be a hostname matching #{NODE_NAME_SHAPE.inspect}; " \
                    "#{candidate.inspect} cannot name a cluster node"
            end

            lowered = name.downcase
            # $env:COMPUTERNAME is never an IP: an address candidate is a wrong
            # kind of name, not a hostname to truncate.
            if Fog::Hyperv::Utils::HostInput.ip_literal?(lowered)
              raise ArgumentError,
                    "expected_node must be a hostname, not an IP address: #{candidate.inspect} " \
                    'cannot name a cluster node ($env:COMPUTERNAME is never an IP)'
            end

            # An FQDN matches under its full form AND its short label: a node's
            # COMPUTERNAME is the label, never the dotted form.
            short = lowered.split('.').first
            [lowered, short, short[0, NETBIOS_MAX_LENGTH]]
          end
          candidates = candidates.uniq

          if candidates.empty?
            raise ArgumentError,
                  'expected_node is empty: the node-identity guard needs at least one hostname to accept'
          end

          quoted = candidates.map { |name| Fog::Hyperv::Utils::PsQuote.quote(name) }.join(', ')
          "if ($env:COMPUTERNAME -notin @(#{quoted})) { throw \"fog_hyperv node identity mismatch: $env:COMPUTERNAME\" }"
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
        def build_read_script(vm_id: nil, name: nil)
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
          else
            filter = '@(Get-ClusterGroup)'
            preamble = BULK_VM_ID_MAP
            id_source = '$vmIdText = if ($group.VmID) { [string]$group.VmID } else { [string]$fogVmId[[string]$group.Name] }'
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
              $groups = @($groups | Where-Object { $_.GroupType -eq 'VirtualMachine' })
              $answer['roles'] = @(foreach ($group in $groups) {
                #{id_source}
                $preferredOwners = $null
                try {
                  $preferredOwners = @(Get-ClusterOwnerNode -Group $group | ForEach-Object { @($_.OwnerNodes) | ForEach-Object { [string]$_.Name } })
                } catch {
                  $preferredOwners = $null
                }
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

        # Build the role-removal shell: resolves the group from the GUID, asserts one VM role with
        # matching id, removes it, and requires the ClusterObjectNotFound read-back to prove it.
        def build_removal_script(vm_id)
          vm_id = validate_role_identifier!(vm_id, __method__)

          <<~SCRIPT
            & {
              $WarningPreference = 'SilentlyContinue'
              #{VM_ID_HELPER}
              $vmid = '#{vm_id}'
              $miss = ''
              try {
                $groups = @(Get-ClusterGroup -VMId ([guid]$vmid))
              } catch {
                $fullyQualifiedErrorId = [string]$_.FullyQualifiedErrorId
                if ($fullyQualifiedErrorId -like 'PSArgument*') { $miss = 'PSArgument' } else { throw }
              }
              if ($miss -ne 'PSArgument') {
                if ($groups.Count -ne 1) { throw ('the role read answered ' + $groups.Count + ' groups for one machine id; exactly one is required to remove a role') }
                $group = $groups[0]
                if ($group.GroupType -ne 'VirtualMachine') { throw ('the matched cluster group is not a virtual machine role; refusing to remove it') }
                $resolvedId = Get-FogHypervGroupVmId $group
                if ($resolvedId -eq '') { throw ('the matched cluster group carries no machine id at all; refusing to remove it') }
                if ($resolvedId -ine $vmid) { throw ('the matched cluster group carries a different machine id than the one asked about; refusing to remove it') }
                $null = Remove-ClusterGroup -Name $group.Name -Force -RemoveResources
                try {
                  $left = @(Get-ClusterGroup -Name $group.Name)
                } catch {
                  $fullyQualifiedErrorId = [string]$_.FullyQualifiedErrorId
                  if ($fullyQualifiedErrorId -notlike 'ClusterObjectNotFound*') { throw }
                  $left = $null
                }
                if ($null -ne $left) {
                  if ($left.Count -eq 0) { throw ('the role read-back answered no group without the expected miss error; the removal is not proven') }
                  throw ('the clustered role is still present after the removal was issued')
                }
              }
            }
          SCRIPT
        end

        # Refuse anything but exactly true/false before a failback write. Raises client-side.
        def validate_failback_flag!(value)
          return value if [true, false].include?(value)

          raise ArgumentError,
                "auto_failback must be exactly true or false; this is a write, and #{value.inspect} " \
                'cannot say which of the two the cluster should be set to'
        end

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

        # Build the failback-write shell: sets AutoFailbackType (0 off / 1 on) after the same triple
        # identification the removal demands, proves it by read-back, answers a JSON verdict.
        def build_failback_script(id:, enabled:)
          id = validate_role_identifier!(id, __method__)
          wanted = enabled ? 1 : 0

          <<~SCRIPT
            & {
              $WarningPreference = 'SilentlyContinue'
              #{VM_ID_HELPER}
              $cluster = Get-Cluster
              $answer = [ordered]@{ clusterName = [string]$cluster.Name; result = ''; error = ''; wanted = #{wanted}; actual = $null }
              try {
                $groups = @(Get-ClusterGroup -VMId ([guid]'#{id}'))
                if ($groups.Count -ne 1) { throw ('the role read answered ' + $groups.Count + ' groups for one machine id; exactly one is required to set its failback') }
                $group = $groups[0]
                if ($group.GroupType -ne 'VirtualMachine') { throw 'the matched cluster group is not a virtual machine role; refusing to configure it' }
                $resolvedId = Get-FogHypervGroupVmId $group
                if ($resolvedId -eq '') { throw 'the matched cluster group carries no machine id at all; refusing to configure it' }
                if ($resolvedId -ine '#{id}') { throw 'the matched cluster group carries a different machine id than the one asked about; refusing to configure it' }
                try {
                  $group.AutoFailbackType = #{wanted}
                  $recheck = @(Get-ClusterGroup -Name $group.Name) | Select-Object -First 1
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
          text = stdout.to_s.strip
          if text.empty?
            raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                  'the clustered failback write succeeded and printed nothing; the script always prints ' \
                  'its verdict, so silence is not a readable outcome'
          end

          payload = begin
            Fog::Hyperv.uncamelize(Fog::JSON.decode(text))
          rescue StandardError => e
            raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                  "the clustered failback write did not answer with the JSON object this request defines (#{e.class})"
          end
          unless payload.is_a?(Hash)
            raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                  "the clustered failback write answered #{payload.class} where the script emits a single object"
          end
          if payload[:cluster_name].to_s.empty?
            raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                  'the clustered failback write came back without the answering cluster name, so the answer ' \
                  'cannot be attributed to any cluster'
          end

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

        # Build the preferred-owners-write shell: Set-ClusterOwnerNode after triple identification,
        # proved by re-reading Get-ClusterOwnerNode. The set comparison stays inside the if parens.
        def build_owner_nodes_script(id:, owner_nodes:)
          id = validate_role_identifier!(id, __method__)
          names = validate_owner_nodes!(owner_nodes, __method__)
          owners_literal = names.empty? ? "''" : "@('#{names.join("','")}')"
          wanted_literal = names.map { |name| "'#{name}'" }.join(', ')

          <<~SCRIPT
            & {
              $WarningPreference = 'SilentlyContinue'
              #{VM_ID_HELPER}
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
                  # 5.1 closes an if condition at the first unmatched ')': the
                  # comparison has to be inside the parentheses, or the block
                  # lands after a comparison and the script never parses.
                  $answer['result'] = if (((@($readback | ForEach-Object { $_.ToLowerInvariant() }) | Sort-Object) -join '|') -eq ((@($wanted | ForEach-Object { $_.ToLowerInvariant() }) | Sort-Object) -join '|')) { 'applied' } else { 'refused' }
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
        # exactly the wanted set (case/order-insensitive); a nil read-back is unknown, not agreement.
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

            actual_set = Array(actual).map { |name| name.to_s.downcase }.sort
            wanted_set = Array(wanted).map { |name| name.to_s.downcase }.sort
            unless actual_set == wanted_set
              raise Fog::Hyperv::Errors::RolePropertyWriteRefused,
                    'the preferred-owners write answered applied but the fresh read-back does not name ' \
                    'the set that was asked for'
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

        # Turn the read script's stdout into role rows, refusing any answer not tied to the machine
        # asked about. Unfiltered reads keep only VirtualMachine groups; a failed owner read leaves
        # preferredNodeNames nil (unknown, distinct from unset []).
        #
        # @param stdout [String] raw stdout of the read script
        # @param cluster_name [String,nil] expected cluster, if known
        # @param vm_id [String,nil] machine id the read was filtered by
        # @param name [String,nil] group name the read was filtered by
        # @return [Array<Hash>] role rows, :vm_id / :virtual_machine_id carrying the GUID
        def parse_role_read(stdout, cluster_name: nil, vm_id: nil, name: nil)
          text = stdout.to_s.strip
          if text.empty?
            raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                  'the clustered role read succeeded and printed nothing; the read script always prints ' \
                  'its answer, so silence is not a readable outcome'
          end

          payload = begin
            Fog::Hyperv.uncamelize(Fog::JSON.decode(text))
          rescue StandardError => e
            raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                  "the clustered role read did not answer with the JSON object this request defines (#{e.class})"
          end
          unless payload.is_a?(Hash)
            raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                  "the clustered role read answered #{payload.class} where the script emits a single object"
          end

          answer = payload[:cluster_name].to_s
          if answer.empty?
            raise Fog::Hyperv::Errors::RoleReadUninterpretable,
                  'the clustered role read came back without the answering cluster name, so the answer ' \
                  'cannot be attributed to any cluster'
          end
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
