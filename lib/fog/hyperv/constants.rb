# frozen_string_literal: true

module Fog::Hyperv
  # General GUID format, version-free: Hyper-V mints v4 GUIDs, but an imported
  # or legacy machine can arrive with another version, and a version-strict
  # shape silently misroutes those identifiers to a name filter.
  #
  # @note Deliberately unanchored — consumers interpolate it mid-regex (WMI
  #   device paths); wrap it or use GUID_SHAPE for whole-string identity.
  GUID = /\h{8}-\h{4}-\h{4}-\h{4}-\h{12}/i

  # Canonical whole-string GUID identity shape (anchored, version-free).
  GUID_SHAPE = /\A#{GUID}\z/

  # The VMId a REAL management-OS adapter carries: Hyper-V answers the
  # management adapter's VMId as the all-zero GUID — truthy and present — so
  # a request that branches on vm_id alone dials Get-VM with it. Requests
  # that route VM-vs-management treat it as the management marker.
  MANAGEMENT_OS_VM_ID = '00000000-0000-0000-0000-000000000000'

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
