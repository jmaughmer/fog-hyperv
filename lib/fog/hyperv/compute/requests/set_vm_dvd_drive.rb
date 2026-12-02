# frozen_string_literal: true

class Fog::Hyperv::Compute
  class Real
    # The write and its fresh re-read ride one shell; -Passthru answers the drive as it
    # was BEFORE the change, so it is dropped and the list closes with the read returned.
    def set_vm_dvd_drive(id:, vm_id:, computer_name: nil, **options)
      require 'fog/hyperv/utils/dvd_media'
      require 'fog/hyperv/utils/ps_quote'
      options.delete(:passthru)
      return_fields = options.delete(:_return_fields)
      claimed = Array(options[:_always_include])
      # Drop unset model flags (DvdDrive#update always passes allow_unverified_paths),
      # but preserve an explicit path: nil from direct callers as well as claimed keys.
      options = options.reject { |key, value| value.nil? && key != :path && !claimed.include?(key) }
      media_only = options.key?(:path) &&
                   (options.keys - %i[path _always_include allow_unverified_paths]).empty? &&
                   (claimed - %i[path]).empty?
      write =
        if media_only
          literal = options[:path].nil? ? '$null' : "'#{Fog::Hyperv::Utils::PsQuote.escape(options[:path].to_s)}'"
          [Fog::Hyperv::Utils::DvdMedia.media_dance(literal,
                                                    request: 'set_vm_dvd_drive',
                                                    allow_unverified: options[:allow_unverified_paths] == true), {}]
        else
          ['$DVD | Set-VMDvdDrive', options]
        end
      run_cmdlist(
        [
          ['$VM = Get-VM', { id: vm_id }],
          ['$DVD = $VM | Get-VMDvdDrive', { _by_id: id }],
          write,
          ['$DVD = $VM | Get-VMDvdDrive', { _by_id: id, _return_fields: return_fields }]
        ],
        target_computer: computer_name
      )
    end
  end

  # Answers the fixture drive unchanged; an unknown drive Id answers nil (Real raises
  # there, where the null $DVD fails the piped Set-VMDvdDrive binding).
  class Mock
    def set_vm_dvd_drive(**options)
      requires options, :id, :vm_id

      handle_mock_response(_method: 'get_vm_dvd_drive', **options).find do |candidate|
        candidate[:vm_id].casecmp(options[:vm_id].to_s).zero? &&
          candidate[:id].to_s.casecmp(options[:id].to_s).zero?
      end
    end
  end
end
