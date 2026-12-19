# frozen_string_literal: true

require 'fog/json'

module Fog
  module Hyperv
    module Utils
      # The shell and reading rules behind the Cluster Shared Volume read. The
      # projection is explicit because fog's depth-1 transport serialises
      # SharedVolumeInfo as its type name, so a path needs cmdlet AND Test-Path.
      module ClusterCapacity
        module_function

        ONLINE_STATE = 2
        # The canonical anchored shape (Fog::Hyperv::GUID_SHAPE), aliased so
        # the script builders and ClusterRole read one definition.
        GUID_SHAPE = Fog::Hyperv::GUID_SHAPE

        # Refuses options the volume read cannot honour; returns the expected cluster id.
        def validate_read_request!(id, options)
          unknown = options.keys.reject { |key| key.to_s.start_with?('_') }
          unless unknown.empty?
            raise ArgumentError,
                  "get_cluster_shared_volume cannot honour #{unknown.join ', '}; it reads every volume of " \
                  'the cluster behind the endpoint, optionally checked against an expected cluster id ' \
                  'or narrowed to one volume name'
          end

          cluster_id = id.to_s.strip
          return cluster_id if cluster_id.empty? || cluster_id.match?(GUID_SHAPE)

          raise ArgumentError,
                'get_cluster_shared_volume takes the expected cluster as a canonical GUID, so the ' \
                'answering cluster can be checked against it'
        end

        def build_read_script
          <<~SCRIPT
            & {
            $WarningPreference = 'SilentlyContinue'
            $cluster = Get-Cluster
            $answer = [ordered]@{ clusterName = [string]$cluster.Name; clusterId = [string]$cluster.Id; volumes = @() }
            $answer['volumes'] = @(foreach ($csv in @(Get-ClusterSharedVolume)) {
              $infos = @($csv.SharedVolumeInfo | Where-Object { $null -ne $_ })
              $info = if ($infos.Count -eq 1) { $infos[0] } else { $null }
              $partition = if ($null -ne $info) { @($info.Partition)[0] } else { $null }
              $path = if ($null -ne $info) { [string]$info.FriendlyVolumeName } else { '' }
              if ($path -ne '' -and -not (Test-Path -LiteralPath $path)) { $path = '' }
              [ordered]@{
                name = [string]$csv.Name
                id = [string]$csv.Id
                state = [int]$csv.State
                ownerNode = [string]$csv.OwnerNode
                volumePath = $path
                sharedVolumeInfoCount = $infos.Count
                size = if ($null -ne $partition) { $partition.Size } else { $null }
                freeSpace = if ($null -ne $partition) { $partition.FreeSpace } else { $null }
                percentFree = if ($null -ne $partition) { $partition.PercentFree } else { $null }
                faultState = if ($null -ne $info) { [string]$info.FaultState } else { '' }
                maintenanceMode = if ($null -ne $info) { [bool]$info.MaintenanceMode } else { $false }
                redirectedAccess = if ($null -ne $info) { [bool]$info.RedirectedAccess } else { $false }
              }
            })
            ConvertTo-Json -Compress -Depth 4 -InputObject $answer
            }
          SCRIPT
        end

        # Refuses every answer that cannot be tied to a cluster: silence,
        # undecodable output, a missing or mismatched answering cluster, a nameless
        # row, a non-integer state, multiple SharedVolumeInfo entries, an Online row
        # whose path failed Test-Path. An empty list IS the answer.
        # rubocop:disable-next Metrics/MethodLength -- one shape table for every answer the endpoint may give
        def parse_capacity_read(stdout, cluster_id: nil, cluster_name: nil)
          text = stdout.to_s.strip
          if text.empty?
            raise Fog::Hyperv::Errors::ClusterCapacityUninterpretable,
                  'the shared volume read succeeded and printed nothing; the read script always prints ' \
                  'its answer, so silence is not a readable outcome'
          end

          payload = begin
            Fog::Hyperv.uncamelize(Fog::JSON.decode(text))
          rescue StandardError => e
            raise Fog::Hyperv::Errors::ClusterCapacityUninterpretable,
                  "the shared volume read did not answer with the JSON object this request defines (#{e.class})"
          end
          unless payload.is_a?(Hash)
            raise Fog::Hyperv::Errors::ClusterCapacityUninterpretable,
                  "the shared volume read answered #{payload.class} where the script emits a single object"
          end

          answer = payload[:cluster_name].to_s.strip
          if answer.empty?
            raise Fog::Hyperv::Errors::ClusterCapacityUninterpretable,
                  'the shared volume read came back without the answering cluster name, so the answer ' \
                  'cannot be attributed to any cluster'
          end
          if cluster_name && answer.casecmp(cluster_name).nonzero?
            raise Fog::Hyperv::Errors::ClusterCapacityUninterpretable,
                  'the shared volume read was answered by a different cluster than the one named'
          end

          expected = cluster_id.to_s.strip
          unless expected.empty?
            unless expected.match?(GUID_SHAPE)
              raise Fog::Hyperv::Errors::ClusterCapacityUninterpretable,
                    'the shared volume read was asked for a cluster by an identifier that is not a ' \
                    'canonical GUID, so the answering cluster cannot be checked against it'
            end
            answered = payload[:cluster_id].to_s.strip
            if answered.empty?
              raise Fog::Hyperv::Errors::ClusterCapacityUninterpretable,
                    'the shared volume read came back without the answering cluster id, so a read ' \
                    'asked for by cluster id cannot be attributed to the cluster it expects'
            end
            if answered.casecmp(expected).nonzero?
              raise Fog::Hyperv::Errors::ClusterCapacityUninterpretable,
                    'the shared volume read was answered by a different cluster than the one asked for'
            end
          end

          volumes = [payload[:volumes]].flatten.compact
          return [] if volumes.empty?

          volumes.map { |row| validate_capacity_row!(row) }
        end

        # Refusals, never repairs: a row that passes is returned with its own values.
        def validate_capacity_row!(row)
          unless row.is_a?(Hash)
            raise Fog::Hyperv::Errors::ClusterCapacityUninterpretable,
                  "a shared volume row came back as #{row.class}: #{row.inspect}; the " \
                  'projection answers every volume as a hashtable, and a scalar in its ' \
                  'place means the answer was not the projection read at all'
          end

          row = row.dup

          if row[:name].to_s.strip.empty?
            raise Fog::Hyperv::Errors::ClusterCapacityUninterpretable,
                  'a shared volume row came back without a name; a volume that cannot be named ' \
                  'cannot be placed onto or excluded with a reason'
          end
          row[:name] = row[:name].to_s.strip

          unless row[:state].is_a?(Integer)
            raise Fog::Hyperv::Errors::ClusterCapacityUninterpretable,
                  "the shared volume row named #{row[:name]} carried state #{row[:state].inspect}; " \
                  'the projection answers state as an integer (2 = Online, 3 = Offline)'
          end

          count = row[:shared_volume_info_count]
          unless count.nil? || count.is_a?(Integer)
            raise Fog::Hyperv::Errors::ClusterCapacityUninterpretable,
                  "the shared volume row named #{row[:name]} carried a SharedVolumeInfo count that is not a number"
          end
          if count.to_i > 1
            raise Fog::Hyperv::Errors::ClusterCapacityUninterpretable,
                  "the shared volume row named #{row[:name]} answered #{count} SharedVolumeInfo " \
                  'entries; only the single-entry shape is supported, and guessing which ' \
                  'entry holds the mount path could place disks on the wrong volume'
          end

          if row[:state] == ONLINE_STATE && row[:volume_path].to_s.strip.empty?
            raise Fog::Hyperv::Errors::ClusterCapacityUninterpretable,
                  "the shared volume row named #{row[:name]} is Online but named no mount path that " \
                  'exists on the dialled node; an online volume without a usable path is the ' \
                  'contradiction that sends a disk create into a missing directory'
          end

          row[:volume_path] = nil if row[:volume_path].to_s.strip.empty?

          row
        end
      end
    end
  end
end
