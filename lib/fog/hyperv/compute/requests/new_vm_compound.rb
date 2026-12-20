# frozen_string_literal: true

require 'fog/hyperv/utils/vm_compound'

class Fog::Hyperv::Compute
  class Real
    # The whole direct create in one script. Answers the rows, or FOG_ERROR with the failed step
    # and the id of the machine, so the caller can roll back. Never retried: a second run would
    # build a second machine.
    # @param attrs [Hash] the create keys (the contract names every one)
    # @return [Hash] the answer — rows on success, FOG_ERROR on a failed step
    def new_vm_compound(**attrs)
      vm = Fog::Hyperv::Utils::VmCompound.normalize!(attrs)
      script = Fog::Hyperv::Utils::VmCompound.build_create_script(vm)
      out = run_cmd(script, _skip_json: true, _target_computer: attrs[:computer_name], _retryable: false)
      Fog::Hyperv::Utils::VmCompound.parse_answer(out.stdout)
    end
  end

  class Mock
    # The fixture answers the same {vm, network_adapters, hard_drives,
    # role_added} shape with mapped rows — the compound path reads it with no
    # machine behind the client.
    def new_vm_compound(**_args)
      handle_mock_response(_method: 'new_vm_compound')
    end
  end
end
