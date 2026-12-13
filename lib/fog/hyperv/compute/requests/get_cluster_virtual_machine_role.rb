# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    require 'fog/hyperv/utils/cluster_role'

    # The clustered roles Hyper-V VMs run as; the role, not Get-VM, says which node
    # owns a machine now. One hash filtered, an array unfiltered, nil only on a
    # positively classified miss — every other state raises. Filters are validated
    # before going on the wire; unrecognised ones are refused, not dropped.
    def get_cluster_virtual_machine_role(**options)
      unknown = options.keys.reject { |key| key.to_s.start_with?('_') || %i[vm_id name include_owners].include?(key) }
      unless unknown.empty?
        raise ArgumentError,
              "get_cluster_virtual_machine_role cannot filter on #{unknown.join ', '}; it reads by " \
              'vm_id or name, and a filter it cannot apply would widen the read to every role'
      end

      vm_id = Fog::Hyperv::Utils::ClusterRole.validate_role_identifier!(options[:vm_id], __method__) unless options[:vm_id].nil?
      name = Fog::Hyperv::Utils::ClusterRole.validate_role_name!(options[:name], __method__) unless options[:name].nil?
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
      unknown = options.keys.reject { |key| key.to_s.start_with?('_') || %i[vm_id name include_owners].include?(key) }
      unless unknown.empty?
        raise ArgumentError,
              "get_cluster_virtual_machine_role cannot filter on #{unknown.join ', '}; it reads by " \
              'vm_id or name, and a filter it cannot apply would widen the read to every role'
      end

      data = handle_mock_response(**options)
      vm_id = Fog::Hyperv::Utils::ClusterRole.validate_role_identifier!(options[:vm_id], __method__) unless options[:vm_id].nil?
      name = Fog::Hyperv::Utils::ClusterRole.validate_role_name!(options[:name], __method__) unless options[:name].nil?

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
