# frozen_string_literal: true

class Fog::Hyperv::Compute
  # A VM hard drive - VHD - file
  class Vhd < Fog::Hyperv::Model
    # rubocop:disable Layout/HashAlignment

    # VHD types
    # @note Defined by Microsoft.Vhd.PowerShell.VhdType
    VHD_TYPE_ENUM_VALUES = {
      Unknown:      0,
      Fixed:        2,
      Dynamic:      3,
      Differencing: 4
    }.freeze

    # VHD formats
    # @note Defined by Microsoft.Vhd.PowerShell.VhdFormat
    VHD_FORMAT_ENUM_VALUES = {
      Unknown: 0,
      VHD:     2,
      VHDX:    3,
      VHDSet:  4
    }.freeze
    # rubocop:enable Layout/HashAlignment

    # @!attribute [r] disk_identifier
    #   @return [String] the guid of this VHD
    identity :disk_identifier

    # @!attribute [r] computer_name
    #   @return [String] the name of the computer hosting this VHD
    attribute :computer_name

    # @!attribute [r] attached
    #   @return [Boolean] is the VHD attached to something
    attribute :attached, type: :boolean
    # @!attribute [r] block_size
    #   @return [Integer] the block size of the VHD in bytes
    attribute :block_size, type: :integer
    # @!attribute [r] disk_number
    #   @return [Integer,nil] the disk number
    attribute :disk_number
    # @!attribute [r] file_size
    #   @return [Integer,nil] the size of the VHD file in bytes
    attribute :file_size
    # @!attribute [r] logical_sector_size
    #   @return [512, 4096] the logical sector size for the VHD in bytes
    attribute :logical_sector_size, type: :integer
    # @!attribute [r] minimum_size
    #   @return [Integer,nil] the minimum possible size of the VHD in bytes, for shrinking purposes
    attribute :minimum_size
    # @!attribute [r] parent_path
    #   @return [String,nil] the path to the parent VHD
    attribute :parent_path
    # @!attribute [r] path
    #   @return [String,nil] the path to the VHD on disk
    attribute :path
    # @!attribute [r] pool_name
    #   @return [String] the name of the pool storing this VHD
    attribute :pool_name
    # @!attribute physical_sector_size_bytes
    #   @return [512, 4096] the physical sector size for the VHD in bytes
    attribute :physical_sector_size, type: :integer
    # @!attribute size
    #   @return [Integer,nil] the size of the VHD in bytes
    #   @note Defaults to 32GB if not specified
    attribute :size, default: 32 * 1024 * 1024 * 1024
    # @!attribute [r] vhd_format
    #   @return [:Unknown, :VHD, :VHDX, :VHDSet] the format of the VHD
    #   @see VHD_FORMAT_ENUM_VALUES
    attribute :vhd_format, type: :hypervenum, default: :VHDX, values: VHD_FORMAT_ENUM_VALUES
    # @!attribute [r] vhd_type
    #   @return [:Unknown, :Fixed, :Dynamic, :Differencing] the type of the VHD
    #   @see VHD_TYPE_ENUM_VALUES
    attribute :vhd_type, type: :hypervenum, default: :Dynamic, values: VHD_TYPE_ENUM_VALUES

    # @!attribute [r] basename
    #   @return [String] the basename of the VHD file, without extension
    attribute :basename

    # @!attribute [r] unc_path
    # @return [String] the UNC path to the VHD file in a cluster
    def unc_path
      requires :path

      "\\\\#{computer_name || 'localhost'}\\#{path.tr ':', '$'}"
    end

    # Save the VHD to Hyper-V
    def create
      if basename
        requires :vm

        attributes[:path] ||= vm.build_vhd_path("#{basename}.#{vhd_ext}")
      end

      requires_one :path, :disk_number

      attrs = {
        source_disk: disk_number,
        logical_sector_size_bytes: logical_sector_size,
        physical_sector_size_bytes: physical_sector_size
      }.compact
      case vhd_type
      when :Dynamic
        attrs[:dynamic] = true
        requires :size unless disk_number
      when :Differencing
        requires :parent_path
        attrs[:differencing] = true
        attrs[:parent_path] = parent_path
        attrs.delete :source_disk
        attrs.delete :logical_sector_size_bytes
      when :Fixed
        attrs[:fixed] = true
        requires :size unless disk_number
      else
        raise "Invalid VHD type #{vhd_type.inspect}, must be :Dynamic, :Fixed, or :Differencing"
      end

      merge_attributes(
        service.new_vhd(
          computer_name: computer_name,

          path: path,
          block_size_bytes: block_size,
          size_bytes: size,
          **attrs,

          _return_fields: self.class.attributes - %i[basename]
        )
      )
    end

    def update
      requires :path

      return self unless changed?(:size)

      service.resize_vhd(
        computer_name: old.computer_name,
        path: old.path,

        size_bytes: size
      )
      @old.size = size

      self
    end

    # Reload the VHD attributes from Hyper-V
    def reload
      requires_one :path, :disk_number

      data = service.get_vhd(
        computer_name: computer_name,
        path: path,
        disk_number: disk_number,

        _return_fields: self.class.attributes - %i[basename]
      )
      return unless data

      merge_attributes(data)
    end

    # Remove the VHD from disk
    def destroy
      requires :path

      # Refused before any traffic: a path this side cannot name exactly is a
      # scope this side cannot bound, and the old render widened it — the
      # "#{path}.*" sibling glob reached Remove-Item -Path as a wildcard, so a
      # name like web[12].vhdx swept up web1.vhdx and web2.vhdx beside it. One
      # literal file goes now, or nothing does.
      exact = Fog::Hyperv::Utils::DestructivePath.validate_destructive_path!(path, __method__)

      # The scan, the delete and the empty-folder cleanup ride ONE script in
      # ONE shell (they used to cost two shells and their full round trips).
      # The script answers one verdict word and this method only decides on
      # it; anything the shell answers that is not a verdict is an error,
      # never a guess.
      components = exact.split('\\')
      vmpath = components[0..-2].join '\\'
      answer = service.run_cmdlist(
        [[build_removal_script(exact, vmpath, clean_folder: components[-2] == vm.name), {}]],
        skip_json: true,
        target_computer: computer_name
      ).stdout.to_s.strip

      case answer
      when 'DELETED'
        true
      when 'CHAIN'
        raise Fog::Hyperv::Errors::CheckpointChainRefused,
              "refusing to delete #{exact.inspect}: a child disk in #{vmpath.inspect} names it as " \
              'its parent — deleting it would orphan the checkpoint chain above it. Remove or merge ' \
              'the checkpoints (or the child disks) first'
      when 'ABSENT'
        # The old Remove-Item answered a missing file as a Stop error; a
        # caller who asked to delete what is not there has a right to know.
        raise Fog::Hyperv::Errors::PSError.new(
          Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('', "Remove-Item cannot find #{exact.inspect}", 1),
          'When deleting a disk that was already gone'
        )
      else
        raise Fog::Hyperv::Errors::PSError.new(
          Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(answer, '', 1),
          "When deleting #{exact.inspect}: the cleanup answered #{answer[0, 60].inspect}, " \
          'not a known verdict'
        )
      end
    end

    # One script, verdict-word protocol:
    #
    #   CHAIN   — a child disk in this folder names the file as its parent
    #             (the checkpoint .avhdx -> parent .vhdx shape). Deleting the
    #             parent under them orphans every child, so nothing is
    #             removed and the caller is told; deciding the chain (merge
    #             the checkpoints, walk it) is the caller's domain — fog only
    #             refuses the silent orphan. The ParentPath comparison rides
    #             PowerShell's case-insensitive -eq, right for NTFS paths,
    #             and an uncertain hit answers CHAIN: refuse, never delete.
    #   ABSENT  — the file was already gone.
    #   DELETED — the file is gone; when the folder is this machine's own
    #             (named after it) it goes too, but only on the strength of
    #             an enumeration that RAN and found nothing — the old
    #             Test-Path root\* guard answered $false for an unreadable
    #             folder exactly as for an empty one and failed open into a
    #             recursive delete.
    def build_removal_script(exact, vmpath, clean_folder:)
      kill = Fog::Hyperv::Utils::PsQuote.quote(exact)
      folder = Fog::Hyperv::Utils::PsQuote.quote(vmpath)
      lines = [
        "$fogKill = #{kill}",
        "$fogDir = #{folder}",
        "$fogKids = @(Get-VHD -Path (Join-Path $fogDir '*') -ErrorAction SilentlyContinue",
        '    | Where-Object { $_.ParentPath -eq $fogKill })',
        "if ($fogKids.Count -gt 0) { 'CHAIN' }",
        "elseif (-not (Test-Path -LiteralPath $fogKill)) { 'ABSENT' }",
        'else {',
        '  Remove-Item -LiteralPath $fogKill -Force'
      ]
      if clean_folder
        lines << '  if (Test-Path -LiteralPath $fogDir -PathType Container) {'
        lines << '    $fogLeft = @(Get-ChildItem -LiteralPath $fogDir -Force)'
        lines << '    if ($fogLeft.Count -eq 0) { Remove-Item -LiteralPath $fogDir -Force }'
        lines << '  }'
      end
      lines.push("  'DELETED'", '}')
      lines.join("\n")
    end

    # Optimizes the VHD on disk
    #
    # @param mode [:full,:pretrimmed,:prezeroed,:quick,:retrim,nil] the optimization mode to use,
    #   will default to :full/:quick depending on VHD type
    def optimize(mode: nil)
      requires :path

      service.optimize_vhd(
        computer_name: computer_name,
        path: path,
        mode: mode
      )
      true
    end

    private

    def merge_attributes(new_attributes = {})
      new_attributes[:parent_path] = nil if new_attributes[:parent_path] == ''
      new_attributes[:basename] = File.basename(new_attributes[:path].split('\\').last, '.*') if new_attributes[:path]

      super
    end

    def vhd_ext
      ext = vhd_format&.downcase || 'vhdx'
      ext = 'vhds' if ext.downcase == 'vhdset'
      ext = 'vhdx' if ext.downcase == 'unknown'
      ext
    end
  end
end
