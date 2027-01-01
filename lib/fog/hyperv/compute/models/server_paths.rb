# frozen_string_literal: true

module Fog
  module Hyperv
    class Compute
      # Composing where a machine's disks and configuration live: the disk
      # path builder, the named placement folder, and the config-root joins.
      # Every refusal here names the path it refused, because a relative join
      # resolves against the remote shell's working directory, not the machine.
      module ServerPaths
        # Path shapes Windows treats as one exact location: a rooted drive letter or a UNC share.
        ABSOLUTE_PATH = %r{\A(?:[A-Za-z]:[\\/]|[\\/]{2}\w[\w.-]*[\\/])}i

        # Build a path for where to store a VHD of a given name
        # @return [String] the absolute path for the VHD
        # @raise [Fog::Hyperv::Errors::InvalidPlacementPath] when neither a
        #   placement folder nor the host's disk root can compose an absolute
        #   path.
        def build_vhd_path(filename = nil)
          requires :name

          folder = placement_folder
          path =
            if folder
              [folder, filename].compact.join('\\')
            else
              disk_root = computer&.virtual_hard_disk_path
              if disk_root.nil? || disk_root.strip.empty?
                raise Fog::Hyperv::Errors::InvalidPlacementPath,
                      "Refusing to build a disk path for '#{name}': no placement folder was given and " \
                      "the hosting computer #{computer_name.inspect} answers no disk root to build under. " \
                      'The join would come out relative and the remote shell would resolve it against ' \
                      'its own working directory, not the machine.'
              end
              [disk_root, name, filename].compact.join('\\')
            end
          # Segment-level, not substring: `a..b.vhdx` is a legal Windows filename,
          # but a `..` segment resolves above every root the join named — outside
          # the storage the delete sweep is allowed to name, where it becomes an
          # orphan no later guard can clean up.
          if path.split(%r{[\\/]}).include?('..')
            raise Fog::Hyperv::Errors::InvalidPlacementPath,
                  "Refusing the disk path #{path.inspect} built for '#{name}': a '..' segment " \
                  'resolves above the storage root the join named, outside every folder the ' \
                  'delete sweep is allowed to name.'
          end
          unless path =~ ABSOLUTE_PATH
            raise Fog::Hyperv::Errors::InvalidPlacementPath,
                  "Refusing the relative disk path #{path.inspect} built for '#{name}': a relative path " \
                  'is resolved against the remote shell\'s working directory, not the machine\'s storage.'
          end
          path
        end

        private

        # The machine's named placement folder, if the caller named one.
        # @return [String, nil] the placement folder when one was set
        # @raise [Fog::Hyperv::Errors::InvalidPlacementPath] when the folder
        #   given is not absolute.
        def placement_folder
          return nil if placement_path.nil? || placement_path.to_s.strip.empty?
          unless placement_path =~ ABSOLUTE_PATH
            raise Fog::Hyperv::Errors::InvalidPlacementPath,
                  "Refusing to place '#{name}' in the relative folder #{placement_path.inspect}: a " \
                  'placement folder must be absolute (a drive root or a UNC share); a relative one is ' \
                  'resolved against the remote shell\'s working directory, not the machine\'s storage.'
          end
          placement_path
        end

        # Compose a caller-given configuration path onto the host's config root, absolutely.
        # @return [String] the absolute path
        # @raise [Fog::Hyperv::Errors::InvalidPlacementPath] when the path is
        #   relative and the host answers no config root.
        def join_config_root(path)
          if path.to_s.split(%r{[\\/]}).include?('..')
            raise Fog::Hyperv::Errors::InvalidPlacementPath,
                  "Refusing the config path #{path.inspect}: a '..' segment resolves above the " \
                  'storage root the join named'
          end

          return path if path =~ ABSOLUTE_PATH

          config_root = config_root!("Refusing to resolve the relative config path #{path.inspect}")
          [config_root, path].join('\\')
        end

        # The host's configuration root, refused rather than joined when the host answers none.
        # @param [String] context_message what was being built, for the refusal
        # @return [String] the config root
        # @raise [Fog::Hyperv::Errors::InvalidPlacementPath] when there is no root
        def config_root!(context_message)
          config_root = computer&.virtual_machine_path
          if config_root.nil? || config_root.strip.empty?
            raise Fog::Hyperv::Errors::InvalidPlacementPath,
                  "#{context_message}: the hosting computer #{computer_name.inspect} answers no config root."
          end
          config_root
        end
      end
    end
  end
end
