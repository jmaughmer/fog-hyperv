# frozen_string_literal: true

module Fog::Hyperv
  # Unanchored version-free GUID pattern (consumers interpolate mid-regex; whole-string uses GUID_SHAPE).
  GUID = /\h{8}-\h{4}-\h{4}-\h{4}-\h{12}/i

  # Canonical whole-string GUID identity shape (anchored, version-free).
  GUID_SHAPE = /\A#{GUID}\z/

  # The machine id of a management-OS adapter. As a filter it matches every cluster group.
  EMPTY_GUID = '00000000-0000-0000-0000-000000000000'

  # General enum for on/off toggles as used by Hyper-V
  #
  # @note Defined by Microsoft.HyperV.PowerShell.OnOffState
  ON_OFF_STATE_ENUM_VALUES = %i[
    On
    Off
  ].freeze

  # Possible boot devices
  #
  # A few values - +:VHD+ and +:IDE+, +:NetworkAdapter+ and +:LegacyNetworkAdapter+ - refer to the same actual value,
  # but will be used depending on the generation of the VM.
  #
  # @note Defined by Microsoft.HyperV.PowerShell.BootDevice
  BOOT_DEVICE_ENUM_VALUES = %i[
    Floppy CD IDE LegacyNetworkAdapter NetworkAdapter VHD
  ].freeze
end
