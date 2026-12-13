# frozen_string_literal: true

require 'fog/hyperv/utils/vm_compound'

class Fog::Hyperv::Compute
  class Real
    # The compound direct/clustered create: ONE script composes New-VM, the
    # settings, the Gen 2 firmware + TPM, the adapters (static MACs + VLANs),
    # the VHDs, the optional cluster role (+ failback), and the optional
    # start — the answer is ALWAYS the JSON: the success rows, or the
    # structured FOG_ERROR naming the failing step and the created machine's
    # id, so the caller rolls back cleanly without guessing. Unretryable: a
    # retried create builds the machine twice.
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
