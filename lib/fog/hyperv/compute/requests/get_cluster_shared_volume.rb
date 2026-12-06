# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/cluster_capacity'

    # The Cluster Shared Volumes of the cluster behind the endpoint — where a
    # clustered VM's disks must live. Returns flat volume rows or raises: the read
    # witnesses the answering cluster (checked against an expected id) and a
    # filtered miss answers []. Only id and name are recognised, never dropped.
    def get_cluster_shared_volume(id: nil, name: nil, **options)
      unknown = options.keys.reject { |key| key.to_s.start_with?('_') }
      unless unknown.empty?
        raise ArgumentError,
              "get_cluster_shared_volume cannot honour #{unknown.join ', '}; it reads every volume of " \
              'the cluster behind the endpoint, optionally checked against an expected cluster id ' \
              'or narrowed to one volume name'
      end

      cluster_id = id.to_s.strip
      unless cluster_id.empty? || cluster_id.match?(Fog::Hyperv::Utils::ClusterCapacity::GUID_SHAPE)
        raise ArgumentError,
              'get_cluster_shared_volume takes the expected cluster as a canonical GUID, so the ' \
              'answering cluster can be checked against it'
      end

      script = Fog::Hyperv::Utils::ClusterCapacity.build_read_script
      out = run_cmd(script, _skip_json: true)
      rows = Fog::Hyperv::Utils::ClusterCapacity.parse_capacity_read(out.stdout, cluster_id: cluster_id)

      rows = rows.select { |row| row[:name].casecmp(name.to_s.strip).zero? } unless name.nil?
      rows
    end
  end

  class Mock
    # Mirrors the real answer shapes; the guards apply on either side.
    def get_cluster_shared_volume(id: nil, name: nil, **options)
      unknown = options.keys.reject { |key| key.to_s.start_with?('_') }
      unless unknown.empty?
        raise ArgumentError,
              "get_cluster_shared_volume cannot honour #{unknown.join ', '}; it reads every volume of " \
              'the cluster behind the endpoint, optionally checked against an expected cluster id ' \
              'or narrowed to one volume name'
      end

      cluster_id = id.to_s.strip
      unless cluster_id.empty? || cluster_id.match?(Fog::Hyperv::Utils::ClusterCapacity::GUID_SHAPE)
        raise ArgumentError,
              'get_cluster_shared_volume takes the expected cluster as a canonical GUID, so the ' \
              'answering cluster can be checked against it'
      end

      data = handle_mock_response(**options)
      return data if name.nil?

      data.select { |volume| volume[:name].to_s.casecmp(name.to_s.strip).zero? }
    end
  end
end
