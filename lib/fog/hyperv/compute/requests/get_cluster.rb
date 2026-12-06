# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def get_cluster(**options)
      # Clusters#get rides _by_id:, Cluster#reload rides id:. Fold both here
      # so neither shape can collide with the explicit keyword below — the
      # winner of a duplicated keyword is Ruby's merge order, not a contract.
      by_id = options.delete(:id) || options.delete(:_by_id)
      return run_cmd 'Get-Cluster', _by_id: by_id, **options unless by_id.nil? && options.empty?

      # The shared listing rides the endpoint-AND-credentials key; an endpoint
      # that cannot be keyed bypasses the store rather than sharing on host
      # alone. Filtered reads above never consult the store either.
      key = endpoint_cache_key(include_auth: true)
      return run_cmd('Get-Cluster') if key.nil?

      shared_endpoint_cache("#{key}|cluster-listing", Fog::Hyperv::Utils::Winrm::CLUSTER_LISTING_CACHE_TTL) do
        run_cmd 'Get-Cluster'
      end
    end
  end

  class Mock
    def get_cluster(**args)
      data = handle_mock_response(**args)

      # _by_id and name are filtered by the real request on the host itself, so the
      # mock has to filter too: without this, asking for one cluster answers with
      # whichever cluster the fixture happens to hold, and an identifier that
      # matches nothing answers with that same cluster. Callers arrive with the
      # identifier either as _by_id (Clusters#get) or as id (Cluster#reload), and
      # the real request folds both onto _by_id before it builds the PowerShell.
      id = args[:_by_id] || args[:id]
      data = data.select { |cluster| cluster[:id] == id } if id
      data = data.select { |cluster| cluster[:name] == args[:name] } if args[:name]
      data
    end
  end
end
