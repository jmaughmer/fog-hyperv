# frozen_string_literal: true

# The wire enums Server's attribute declarations reference, kept in their own
# file so the class body stays schema plus behaviour. Required from Server's
# class body: the constants must exist before the `attribute` lines that read
# them, and they live ON Server — the public namespace does not move.
class Fog::Hyperv::Compute::Server
  # rubocop:disable Layout/HashAlignment

  # @note Defined by Microsoft.HyperV.PowerShell.VMState
  VM_STATE_ENUM_VALUES = {
    Other:              1,
    Running:            2,
    Off:                3,
    Stopping:           4,
    Saved:              6,
    Paused:             9,
    Starting:           10,
    Reset:              11,
    Saving:             32_773,
    Pausing:            32_776,
    Resuming:           32_777,
    FastSaved:          32_779,
    FastSaving:         32_780,
    ForceShutdown:      32_781,
    ForceReboot:        32_782,
    Hibernated:         32_783,
    ComponentServicing: 32_784,
    RunningCritical:    32_785,
    OffCritical:        32_786,
    StoppingCritical:   32_787,
    SavedCritical:      32_788,
    PausedCritical:     32_789,
    StartingCritical:   32_790,
    ResetCritical:      32_791,
    SavingCritical:     32_792,
    PausingCritical:    32_793,
    ResumingCritical:   32_794,
    FastSavedCritical:  32_795,
    FastSavingCritical: 32_796
  }.freeze

  # @note Defined by Microsoft.HyperV.PowerShell.VMOperationalStatus
  VM_STATUS_ENUM_VALUES = {
    Ok:                        2,
    Degraded:                  3,
    PredictiveFailure:         5,
    InService:                 11,
    Dormant:                   15,
    SupportingEntityInError:   16,
    CreatingSnapshot:          32_768,
    ApplyingSnapshot:          32_769,
    DeletingSnapshot:          32_770,
    WaitingToStart:            32_771,
    MergingDisks:              32_772,
    ExportingVirtualMachine:   32_773,
    MigratingVirtualMachine:   32_774,
    BackingUpVirtualMachine:   32_776,
    ModifyingUpVirtualMachine: 32_777,
    StorageMigrationPhaseOne:  32_778,
    StorageMigrationPhaseTwo:  32_779,
    MigratingPlannedVm:        32_780,
    CheckingCompatibility:     32_781,
    ApplicationCriticalState:  32_782,
    CommunicationTimedOut:     32_783,
    CommunicationFailed:       32_784,
    NoIommu:                   32_785,
    NoIovSupportInNic:         32_786,
    SwitchNotInIovMode:        32_787,
    IovBlockedByPolicy:        32_788,
    IovNoAvailResources:       32_789,
    IovGuestDriversNeeded:     32_790,
    CriticalIoError:           32_795
  }.freeze

  VM_GENERATION_VALUES = {
    BIOS: 1,
    UEFI: 2
  }.freeze
  # rubocop:enable Layout/HashAlignment
end
