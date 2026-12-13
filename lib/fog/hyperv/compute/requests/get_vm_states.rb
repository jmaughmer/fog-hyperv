# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The direct-mode power-status fan-out source: every machine's id/state in
    # ONE projected read — 50 hosts never pay 50 scans. The state rides the
    # wire integer mapped through the same enum the Server model casts; a
    # value the map cannot name answers nil, never a crash.
    # @return [Array<Hash>] the state rows
    def get_vm_states(computer_name: nil)
      script = <<~PS
        ConvertTo-Json -Compress -Depth 3 -InputObject @(Get-VM | Select-Object Id, State)
      PS
      out = run_cmd(script, _skip_json: true, _target_computer: computer_name)
      state_rows(out.stdout)
    end

    private

    # The batch decode + the enum map; the Mock mirrors this mapping exactly
    # (the mock side cannot ride the private method — it is not a Real).
    def state_rows(stdout)
      body = stdout.to_s.strip
      raise Fog::Hyperv::Errors::ServiceError, 'the states read answered nothing' if body.empty?

      rows = begin
        Fog::Hyperv.wrap_rows(Fog::Hyperv.uncamelize(Fog::JSON.decode(body)))
      rescue StandardError
        raise Fog::Hyperv::Errors::ServiceError, 'the states read answered no decodable JSON'
      end
      names = Fog::Hyperv::Compute::Server::VM_STATE_ENUM_VALUES.invert
      rows.map { |row| { id: row[:id].to_s, state: names[row[:state].to_i] } }
    end
  end

  class Mock
    # The routing key rides the real seam only — a mock answers one endpoint.
    def get_vm_states(**_args)
      names = Fog::Hyperv::Compute::Server::VM_STATE_ENUM_VALUES.invert
      handle_mock_response(_method: 'get_vm_states').map do |row|
        { id: row[:id].to_s, state: names[row[:state].to_i] }
      end
    end
  end
end
