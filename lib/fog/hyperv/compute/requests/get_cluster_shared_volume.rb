# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/cluster_capacity'

    # The Cluster Shared Volumes of the cluster behind the endpoint — where a
    # clustered VM's disks must live. Returns flat volume rows or raises: the read
    # witnesses the answering cluster (checked against an expected id) and a
    # filtered miss answers []. Only id and name are recognised, never dropped.
    def get_cluster_shared_volume(id: nil, name: nil, **options)
      cluster_id = Fog::Hyperv::Utils::ClusterCapacity.validate_read_request!(id, options)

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
      Fog::Hyperv::Utils::ClusterCapacity.validate_read_request!(id, options)

      data = handle_mock_response(_method: 'get_cluster_shared_volume', **options)
      return data if name.nil?

      data.select { |volume| volume[:name].to_s.casecmp(name.to_s.strip).zero? }
    end
  end
end
