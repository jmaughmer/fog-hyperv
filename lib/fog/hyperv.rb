# frozen_string_literal: true

require 'fog/core'

module Fog
  module Attributes
    autoload :Hypervdatetime, File.expand_path('hyperv/fog_extensions/attributes/datetime.rb', __dir__)
    autoload :Hypervenum, File.expand_path('hyperv/fog_extensions/attributes/enum.rb', __dir__)
    autoload :Hypervenumarray, File.expand_path('hyperv/fog_extensions/attributes/enumarray.rb', __dir__)
    autoload :Hypervtimespan, File.expand_path('hyperv/fog_extensions/attributes/timespan.rb', __dir__)
  end

  module Hyperv
    require 'fog/hyperv/constants'
    require 'fog/hyperv/version'

    extend Fog::Provider

    autoload :Compute, File.expand_path('hyperv/compute', __dir__)

    module Errors
      # A general service error occurred
      class ServiceError < Fog::Errors::Error; end

      # A version constrain was not matched
      class VersionError < ServiceError
        attr_reader :version, :required_version, :function

        def initialize(required_version, version, function)
          @function = function
          @required_version = required_version
          @version = version

          super("#{function} requires at least Hyper-V v#{required_version}, you have v#{version}")
        end
      end

      # A powershell call failed
      class PSError < ServiceError
        attr_reader :stdout, :stderr, :exitcode, :info, :message

        def initialize(output, info)
          @stdout = output.stdout
          @stderr = output.stderr
          @exitcode = output.exitcode
          @info = info
          extract_message

          super(@message)
        end

        # def to_s
        #   ret = [super]
        #   ret << info unless info.nil? || info.empty?
        #   ret.join "\n"
        # end

        private

        # rubocop:disable Naming/MemoizedInstanceVariableName -- Extracting message, not reading it
        def extract_message
          stderr = @stderr.to_s.split("\n").map(&:strip).reject(&:empty?)

          # Find a line ending in an error ID
          @message = stderr.find { |line| line =~ /\(0x[0-9a-f]+\)\.?$/ }
          # Find the last line that isn't include error class information
          @message ||= stderr.take_while { |line| !line.start_with? '+' }.last
          # A cmdlet that finds nothing to act on sets $? to false and exits with
          # 1 without writing anything to the error stream, and that exit code is
          # what gets the call raised here, so this is reached often. A message of
          # nil reads as a broken exception wherever it is reported and hides the
          # one thing the call did report, so say what is known instead.
          stdout = @stdout.to_s.lines.map(&:strip).reject(&:empty?).first(3)
          @message ||= [
            "PowerShell exited with code #{@exitcode} without an error message",
            ("writing to stdout instead: #{stdout.join ' '}" unless stdout.empty?)
          ].compact.join ', '
        end
        # rubocop:enable Naming/MemoizedInstanceVariableName
      end

      # An identifier was handed to a clustered-role lookup that cannot identify a
      # role and would change what the remote cmdlet filters on: nil, empty, or the
      # all-zeros GUID, which PowerShell binds as "no filter" rather than "no match"
      # and would return every role on the cluster. Raised client-side, before any
      # wire traffic.
      class InvalidRoleIdentifier < ServiceError; end

      # A clustered-role read came back shaped in a way the code will not guess
      # about: a successful call with no output, or an error whose
      # FullyQualifiedErrorId carries a prefix that has not been measured against
      # a known cluster state. Both are refused rather than read as "no role",
      # because for the callers of this read "no role" licenses destroying disks.
      class RoleReadUninterpretable < ServiceError; end

      # A cluster shared volume read came back in a shape this code refuses to
      # guess about: a successful call with no output, an answer that cannot be
      # attributed to a cluster (no witness name or id, or a different cluster than
      # the one asked for), or a row whose state, name, SharedVolumeInfo count, or
      # online-without-mount-path combination contradicts what the cmdlet is
      # measured to be able to answer. All of these are refused rather than
      # returned, because the answer being avoided is a placement decision onto
      # storage that is not there — the disk create would fail late, on the
      # storage layer, after the VM and its role already exist. A witnessed cluster
      # answering no volumes at all is NOT one of them: zero CSVs is a valid
      # configuration, and that empty list is an answer callers refuse themselves
      # (review F9).
      class ClusterCapacityUninterpretable < ServiceError; end

      # A path was handed to a destructive request (Remove-Item, or the folder
      # cleanup behind it) that cannot name one exact location: blank, a list of
      # paths, a non-string, or a name carrying * ? [ ] — characters -LiteralPath
      # binds as no file at all while the old -Path render expanded them into a
      # set. Raised client-side, before any wire traffic, because the remote
      # cmdlet cannot be the guard: a -Path render has already widened the scope
      # by the time it runs.
      class InvalidDestructivePath < ServiceError; end

      # The same request answered with a body its own script cannot produce: the
      # contained file removal prints REMOVED=true or REMOVED=false and nothing
      # else, so any other stdout — empty, an extra object, advisory text that
      # reached the success stream — leaves "did this delete anything" unknown,
      # and a caller that cleaned up on the strength of it might delete again, or
      # not delete at all, on a guess.
      class RemovalVerdictUninterpretable < ServiceError; end

      # fetch_url_to_path's script ends by printing PULLED=<bytes> and nothing
      # else, so any other stdout — empty, a stray object, an error that printed
      # instead of throwing — leaves "how many verified bytes landed" unknown,
      # and a caller that staged the file on the strength of it would mount a
      # pull this request cannot describe.
      class PullVerdictUninterpretable < ServiceError; end

      # A host-shaped input — the host option that composes an endpoint, the
      # endpoint URL itself, or a name about to be composed into an endpoint —
      # carried something outside the host shape: a shell metacharacter, a
      # space, a scheme no WinRM listener answers on, a name no certificate or
      # Kerberos principal could mean on TLS, or a length no DNS name reaches.
      # Raised client-side, before any wire traffic, because this is the one
      # door a name has to pass before it can name a machine anywhere.
      class InvalidHostInput < ServiceError; end

      # A recursive delete was refused before it reached the wire: the path
      # was a root, was not the machine's own folder, or held files that
      # belong to another machine. Nothing on the host changed.
      class UnsafeDeletion < ServiceError; end

      # A disk delete was refused because the file sits in a checkpoint
      # (differencing) chain that still has child disks: deleting the parent
      # under them would orphan every child. Nothing on the host changed.
      class CheckpointChainRefused < ServiceError; end

      # The underlying file behind a virtual hard drive was asked to be deleted
      # while its shared-disk state was not exactly proven absent.
      # SupportPersistentReservations reads true on a disk several machines
      # share — deleting the file destroys a disk another running machine is
      # reading — and reads nil when the drive was never read through the
      # property. Both answers are refused; only exactly false licenses the
      # delete, and the refusal precedes every mutation of the drive itself.
      class SharedDiskDeleteRefused < ServiceError; end

      # A disk or configuration path was about to be built — for the machine's
      # folder, the host's disk root, or the machine name under it — from parts
      # that cannot compose an absolute location: a placement folder given as
      # relative, a host that answers no disk or configuration root at all, or
      # a machine whose hosting computer cannot be resolved to ask. Raised
      # client-side, before any wire traffic, because the measured outcome of
      # the old join was worse than silence: the relative "name\file.vhdx" it
      # returned was resolved by the remote shell against its own working
      # directory (C:\), landing the disk wherever the session happened to
      # start rather than where the machine lives — and on a cluster, a disk
      # off the placed volume is a disk the cluster cannot follow.
      class InvalidPlacementPath < ServiceError; end

      # A clustered-role write asked about a machine the cluster positively
      # answered is not clustered: the measured PSArgument miss from
      # Get-ClusterGroup -VMId, the same answer the role read turns into
      # nil/NotFound. A read may answer "no role"; a write has nothing left to
      # act on, and this says so instead of applying the setting to a guess.
      class ClusterRoleNotFound < ServiceError; end

      # The cluster refused a role property write, or took the assignment and
      # the proof read-back said otherwise. Measured on HV-CL01 (evidence
      # section 60): group property writes on VM-role groups answer "Unable to
      # save property changes" when refused — that text rides into this error —
      # and a silent no-stick is refused on the read-back disagreement rather
      # than reported as applied.
      class RolePropertyWriteRefused < ServiceError; end
    end

    module Associations
      autoload :Collection, File.expand_path('hyperv/fog_extensions/associations/collection', __dir__)
    end

    module Utils
      autoload :BootOrder, File.expand_path('hyperv/utils/boot_order', __dir__)
      autoload :ClusterCapacity, File.expand_path('hyperv/utils/cluster_capacity', __dir__)
      autoload :ClusterRole, File.expand_path('hyperv/utils/cluster_role', __dir__)
      autoload :ContainedPath, File.expand_path('hyperv/utils/contained_path', __dir__)
      autoload :DestructivePath, File.expand_path('hyperv/utils/destructive_path', __dir__)
      autoload :FilePull, File.expand_path('hyperv/utils/file_pull', __dir__)
      autoload :FolderProof, File.expand_path('hyperv/utils/folder_proof', __dir__)
      autoload :HostInput, File.expand_path('hyperv/utils/host_input', __dir__)
      autoload :Powershell, File.expand_path('hyperv/utils/powershell', __dir__)
      autoload :PsQuote, File.expand_path('hyperv/utils/ps_quote', __dir__)
      autoload :Winrm, File.expand_path('hyperv/utils/winrm', __dir__)
    end

    autoload :Collection, File.expand_path('hyperv/collection', __dir__)
    autoload :Model, File.expand_path('hyperv/model', __dir__)
    autoload :ModelExtends, File.expand_path('hyperv/model', __dir__)
    autoload :ModelIncludes, File.expand_path('hyperv/model', __dir__)
    autoload :VMCollection, File.expand_path('hyperv/collection', __dir__)

    # Attributes a model carries for its own bookkeeping and no cmdlet
    # property names: they must never ride a Select projection, where every
    # name asks the host for a property it does not have.
    NON_WIRE_ATTRIBUTES = %i[placement_path allow_unverified_paths].freeze

    service(:compute, 'Compute')

    # Convert a piece of data from being snake_case to being CamelCase
    def self.camelize(data)
      case data
      when Array
        data.collect { |d| camelize(d) }
      when Hash
        data.each_with_object({}) do |(k, v), hash|
          value = v
          value = camelize(v) if v.is_a?(Hash) || (v.is_a?(Array) && v.all?(Hash))
          hash[camelize(k)] = value
        end
      when Symbol
        camelize(data.to_s).to_sym
      when String
        data.split('_').collect(&:capitalize).join
      else
        data
      end
    end

    # Convert a piece of data from being CamelCase to being snake_case
    def self.uncamelize(data)
      case data
      when Array
        data.collect { |d| uncamelize(d) }
      when Hash
        data.each_with_object({}) do |(k, v), hash|
          value = v
          value = uncamelize(v) if v.is_a?(Hash) || (v.is_a?(Array) && v.all?(Hash))
          hash[uncamelize(k)] = value
        end
      when Symbol
        uncamelize(data.to_s).to_sym
      when String
        data.to_s
            .gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
            .gsub(/([a-z\d])([A-Z])/, '\1_\2')
            .tr('-', '_')
            .downcase.to_sym
      else
        data
      end
    end
  end
end
