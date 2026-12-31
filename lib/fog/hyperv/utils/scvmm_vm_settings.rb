# frozen_string_literal: true

# What create, set and finish share about the settings of an SCVMM machine: how a value is
# read, when the memory bounds may be sent, and the refusals. Each verb renders its own
# arguments and decides when a guard applies.
module Fog::Hyperv::Utils::ScvmmVmSettings
  BOOLEANS = %i[dynamic_memory_enabled highly_available secure_boot_enabled tpm_enabled].freeze
  WHOLE_NUMBERS = %i[cpu_count generation memory memory_maximum memory_minimum].freeze

  # SCVMM rejects the bounds without dynamic memory. A create has to turn it on in the same
  # call. An edit that does not name it leaves it as it is, and it may already be on.
  BOUNDS_ALLOWED = { create: ->(dynamic) { dynamic == true }, edit: ->(dynamic) { dynamic != false } }.freeze

  # A PowerShell condition that refuses the write, and what the refusal says.
  Guard = Struct.new(:condition, :message)

  MACHINE_OFF = Guard.new(%("$($fogVM.Status)" -notmatch 'Off|Stopped'),
                          'dynamic memory, HA, preferred-owner, and TPM settings require the machine Off').freeze

  class << self
    # The settings with every flag, number and owner list read strictly; other keys pass
    # through, and nil stays nil because it means "not named".
    def normalize(settings)
      settings.to_h { |name, value| [name, read(name, value)] }
    end

    # The bounds +policy+ (:create or :edit) lets through, by SCVMM parameter name.
    def memory_bounds(settings, policy)
      return {} unless BOUNDS_ALLOWED.fetch(policy).call(settings[:dynamic_memory_enabled])

      { DynamicMemoryMinimumMB: settings[:memory_minimum], DynamicMemoryMaximumMB: settings[:memory_maximum] }.compact
    end

    def literal(flag) = flag ? '$true' : '$false'

    # An older SCVMM server has no TPMEnabled parameter.
    def tpm_supported(cmdlet)
      Guard.new("@(Get-Command #{cmdlet}).Parameters.Keys -notcontains 'TPMEnabled'",
                "TPM is not supported by #{cmdlet} on this SCVMM server")
    end

    # @param variable the PowerShell variable that holds the +kind+, a machine or a template
    def tpm_generation(variable = '$fogVM', kind = 'machine')
      Guard.new("#{variable}.Generation -ne 2",
                "tpm_enabled requires generation 2 — a Gen 1 #{kind} has no Trusted Platform Module")
    end

    # The guard as create and set render it. Finish throws instead, because its steps report
    # their own failure.
    def refusal(guard)
      <<~PS
        if (#{guard.condition}) {
          Fog-ScvmmSentinel '#{Fog::Hyperv::Utils::Scvmm::REFUSED}' #{Fog::Hyperv::Utils::PsQuote.quote(guard.message)}
          return
        }
      PS
    end

    private

    def read(name, value)
      return Array(value).map { |owner| owner.to_s.strip }.reject(&:empty?) if name == :preferred_owners
      return value if value.nil?
      return Fog::Hyperv::Utils::Scvmm.strict_bool(value, name.to_s) if BOOLEANS.include?(name)
      return Fog::Hyperv::Utils::Scvmm.whole_number(value, name.to_s) if WHOLE_NUMBERS.include?(name)

      value
    end
  end
end
