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

    # Save the VHD to Hyper-V
    def create
      if basename
        requires :vm

        attributes[:path] ||= vm.build_vhd_path("#{basename}.#{vhd_ext}")
      end

      requires_one :path, :disk_number
      # Every New-VHD set needs -Path: a disk_number-only create misses it,
      # and the source-disk sets refuse -SizeBytes outright.
      requires :path if disk_number

      attrs = {
        source_disk: disk_number,
        logical_sector_size_bytes: logical_sector_size,
        physical_sector_size_bytes: physical_sector_size
      }.compact
      case vhd_type
      when :Dynamic
        attrs[:dynamic] = true
        requires :size unless disk_number
        attrs[:size_bytes] = size unless disk_number
      when :Differencing
        requires :parent_path
        attrs[:differencing] = true
        attrs[:parent_path] = parent_path
        attrs.delete :source_disk
        attrs.delete :logical_sector_size_bytes
        # The Differencing set takes an OPTIONAL -SizeBytes: omit it to
        # inherit the parent's sizing. The raw hash is the honest signal —
        # the reader synthesizes the 32 GiB default for unpersisted models.
        attrs[:size_bytes] = size if attributes[:size]
      when :Fixed
        attrs[:fixed] = true
        requires :size unless disk_number
        attrs[:size_bytes] = size unless disk_number
      else
        raise "Invalid VHD type #{vhd_type.inspect}, must be :Dynamic, :Fixed, or :Differencing"
      end

      merge_attributes(
        service.new_vhd(
          computer_name: computer_name,

          path: path,
          block_size_bytes: block_size,
          **attrs,

          _return_fields: self.class.wire_attributes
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

        _return_fields: self.class.wire_attributes
      )
      return unless data

      merge_attributes(data)
    end

    # Remove the VHD from disk
    def destroy
      requires :path

      # Refused before any traffic: a path this side cannot name exactly is a scope
      # this side cannot bound, so one literal file goes now — or nothing does.
      exact = Fog::Hyperv::Utils::DestructivePath.validate_destructive_path!(path, __method__, allow_unc: true)

      # One shell: the script answers one verdict word and only a known verdict
      # decides. An orphan VHD (no vm bound — the collection path binds none)
      # never cleans its folder: nothing proves the folder is any VM's.
      components = exact.split('\\')
      vmpath = components[0..-2].join '\\'
      # A disk directly on a bare drive root (C:\disk.vhdx) splits to "C:";
      # the scan must read the root itself, not the drive-relative "C:".
      vmpath = "#{vmpath}\\" if vmpath.match?(/\A[A-Za-z]:\z/)
      answer = service.run_cmdlist(
        [[build_removal_script(exact, vmpath, clean_folder: vm && components[-2].to_s.casecmp?(vm.name.to_s)), {}]],
        skip_json: true,
        target_computer: computer_name,
        retryable: false
      ).stdout.to_s.strip
      verdict, *detail = answer.lines.map(&:strip).reject(&:empty?)
      return true if verdict == 'DELETED'

      raise_vhd_destroy_verdict(verdict, detail, answer, exact, vmpath)
    end

    # Verdict words, first line of the answer: ABSENT (already gone), CHAIN (a child
    # disk names this file as its parent), UNREADABLE (a candidate could not be read;
    # its paths follow), DELETED (gone; the VM's own folder goes only if empty).
    def build_removal_script(exact, vmpath, clean_folder:)
      kill = Fog::Hyperv::Utils::PsQuote.quote(exact)
      folder = Fog::Hyperv::Utils::PsQuote.quote(vmpath)
      # ABSENT is decided before any scan: a missing folder can no longer surface
      # as UNREADABLE, and the scan never runs for a file that is already gone.
      lines = [
        "$fogTarget = #{kill}",
        "$fogDir = #{folder}",
        "#{Fog::Hyperv::Utils::DestructivePath.unreachable_share_arm(exact)}if (-not (Test-Path -LiteralPath $fogTarget)) { 'ABSENT' }",
        'else {',
        Fog::Hyperv::Utils::VhdChildGuard.scan_half,
        "if ($fogKids.Count -gt 0) { 'CHAIN' }",
        "elseif ($fogUnread.Count -gt 0) { 'UNREADABLE'; $fogUnread }",
        'else {',
        '  Remove-Item -LiteralPath $fogTarget -Force'
      ]
      if clean_folder
        lines << '  if (Test-Path -LiteralPath $fogDir -PathType Container) {'
        lines << '    $fogLeft = @(Get-ChildItem -LiteralPath $fogDir -Force)'
        lines << '    if ($fogLeft.Count -eq 0) { Remove-Item -LiteralPath $fogDir -Force }'
        lines << '  }'
      end
      lines.push("  'DELETED'", '}', '}')
      lines.join("\n")
    end

    private

    # Only a known verdict decides; every other answer surfaces with the host's
    # own text in the error, so an unexpected shape is never read as success.
    def raise_vhd_destroy_verdict(verdict, detail, answer, exact, vmpath)
      case verdict
      when /\AKEPT-UNREACHABLE/
        raise Fog::Hyperv::Errors::OperationRefused,
              "#{exact.inspect} was not deleted: this WinRM session cannot open the share. " \
              'Delete the file on the file server'
      when 'CHAIN'
        raise Fog::Hyperv::Errors::CheckpointChainRefused,
              "refusing to delete #{exact.inspect}: a child disk in #{vmpath.inspect} names it as " \
              'its parent — deleting it would orphan the checkpoint chain above it. Remove or merge ' \
              'the checkpoints (or the child disks) first'
      when 'UNREADABLE'
        raise Fog::Hyperv::Errors::CheckpointChainRefused,
              "refusing to delete #{exact.inspect}: #{detail.size} candidate disk(s) in #{vmpath.inspect} " \
              'could not be read, so whether one still names it as its parent is unknown ' \
              "(#{detail.first(3).join(', ')})"
      when 'ABSENT'
        # A caller who asked to delete what is not there has a right to know.
        raise Fog::Hyperv::Errors::PSError.new(
          Fog::Hyperv::Utils::Winrm::LocalExecOutput.new('', "Remove-Item cannot find #{exact.inspect}", 1),
          'When deleting a disk that was already gone'
        )
      else
        raise Fog::Hyperv::Errors::PSError.new(
          Fog::Hyperv::Utils::Winrm::LocalExecOutput.new(answer, '', 1),
          "When deleting #{exact.inspect}: the cleanup answered #{answer[0, 60].inspect}, not a known verdict"
        )
      end
    end

    def merge_attributes(new_attributes = {})
      new_attributes = (new_attributes || {}).dup

      new_attributes[:parent_path] = nil if new_attributes[:parent_path] == ''
      # An empty path is not a path: only a non-empty path derives a basename.
      given = new_attributes[:path].to_s
      new_attributes[:basename] = File.basename(given.split('\\').last, '.*') unless given.empty?

      super
    end

    def vhd_ext
      # vhd_format is a hypervenum SYMBOL: downcase alone yields a Symbol,
      # and Symbol == String is always false — the comparisons only work on
      # the string form.
      ext = (vhd_format&.to_s || 'vhdx').downcase
      ext = 'vhds' if ext == 'vhdset'
      ext = 'vhdx' if ext == 'unknown'
      ext
    end
  end
end
