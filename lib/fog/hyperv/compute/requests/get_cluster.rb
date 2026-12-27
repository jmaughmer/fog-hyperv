# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    def get_cluster(**options)
      # Clusters#get rides _by_id:, Cluster#reload rides id:. Fold both here
      # so neither shape can collide with the explicit keyword below — the
      # winner of a duplicated keyword is Ruby's merge order, not a contract.
      by_id = options.delete(:id) || options.delete(:_by_id)
      run_cmd 'Get-Cluster', _by_id: by_id, **options
    end
  end

  class Mock
    def get_cluster(**args)
      data = handle_mock_response(_method: 'get_cluster', **args)

      # The real request filters on the host, so the mock filters too. Clusters#get sends
      # _by_id, Cluster#reload sends id.
      id = args[:_by_id] || args[:id]
      data = data.select { |cluster| cluster[:id] == id } if id
      data = data.select { |cluster| cluster[:name] == args[:name] } if args[:name]
      data
    end
  end
end
