# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/cluster_role'

    # The clustered roles Hyper-V VMs run as; the role, not Get-VM, says which node
    # owns a machine now. One hash filtered, an array unfiltered, nil only on a
    # positively classified miss — every other state raises. Filters are validated
    # before going on the wire; unrecognised ones are refused, not dropped.
    def get_cluster_virtual_machine_role(**options)
      vm_id, name = Fog::Hyperv::Utils::ClusterRole.validate_read_filters!(options, __method__)
      include_owners = options[:include_owners].nil? || options[:include_owners]

      script = Fog::Hyperv::Utils::ClusterRole.build_read_script(vm_id: vm_id, name: name, include_owners: include_owners)
      out = run_cmd(script, _skip_json: true)
      rows = Fog::Hyperv::Utils::ClusterRole.parse_role_read(out.stdout, vm_id: vm_id, name: name)
      single = vm_id || name

      return nil if single && rows.empty?

      single ? rows.first : rows
    rescue Fog::Hyperv::Errors::PSError => e
      return nil if Fog::Hyperv::Utils::ClusterRole.not_found_fqe?(Fog::Hyperv::Utils::ClusterRole.extract_fqe(e.stderr))

      raise
    end
  end

  class Mock
    # Mirrors the real answer shapes; the guards apply on either side.
    def get_cluster_virtual_machine_role(**options)
      vm_id, name = Fog::Hyperv::Utils::ClusterRole.validate_read_filters!(options, __method__)
      data = handle_mock_response(_method: 'get_cluster_virtual_machine_role', **options)

      if vm_id
        # Real answers nil on a miss and a bare Hash on a hit; find answers
        # exactly that, so a filtered read has one shape on either side.
        return data.find { |role| role[:virtual_machine_id].to_s.casecmp(vm_id).zero? }
      end

      return data.find { |role| role[:name].casecmp(name).zero? } if name

      data
    end
  end
end
