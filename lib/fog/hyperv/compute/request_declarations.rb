# frozen_string_literal: true

# The service's request declarations, generated from ONE ordered list: every
# name below must have a file under compute/requests/ (the registration gate
# audits both directions — an undeclared file is dead weight on a real
# install, and a declaration with no file is a LoadError at require time).
# The declarations live HERE rather than in compute.rb because the SCVMM
# management-mode surface joins the same list and would push compute.rb past
# the repo's per-file line cap. The list stays alphabetical so a new request
# file announces itself at its slot; fog-core's `request` DSL builds the same
# list it always did, and the mock's method_missing derives from it too.
class Fog::Hyperv::Compute
  REQUESTS = %i[
    add_cluster_virtual_machine_role
    add_scvmm_vm_hard_disk_drive
    add_scvmm_vm_network_adapter
    add_vm_dvd_drive
    add_vm_hard_disk_drive
    add_vm_network_adapter
    attach_vm_boot_dvd
    connect_vm_network_adapter
    convert_vm_network_adapter
    disable_vm_integration_service
    disable_vm_tpm
    disconnect_vm_network_adapter
    edit_scvmm_vm_devices
    eject_vm_dvd_drive
    enable_vm_integration_service
    enable_vm_tpm
    expand_scvmm_vm_hard_disk_drive
    fetch_url_to_path
    finish_scvmm_vm
    get_cluster
    get_cluster_node
    get_cluster_shared_volume
    get_cluster_virtual_machine_role
    get_scvmm_fabric
    get_scvmm_job
    get_scvmm_server_info
    get_scvmm_vm
    get_scvmm_vm_checkpoints
    get_scvmm_vm_display_summary
    get_scvmm_vm_network_adapters
    get_scvmm_vm_states
    get_vhd
    get_vm
    get_vm_bios
    get_vm_checkpoints
    get_vm_com_port
    get_vm_display_summary
    get_vm_dvd_drive
    get_vm_firmware
    get_vm_floppy_disk_drive
    get_vm_hard_disk_drive
    get_vm_host
    get_vm_integration_service
    get_vm_key_protector
    get_vm_network_adapter
    get_vm_network_adapter_vlan
    get_vm_security
    get_vm_states
    get_vm_switch
    grant_scvmm_ip_address
    grant_scvmm_mac_address
    new_scvmm_vm
    new_vhd
    new_vm
    new_vm_compound
    new_vm_switch
    refresh_scvmm_vm
    remove_cluster_virtual_machine_role
    remove_file
    remove_files
    remove_item
    remove_scvmm_vm
    remove_scvmm_vm_checkpoint
    remove_scvmm_vm_hard_disk_drive
    remove_scvmm_vm_network_adapter
    remove_vm
    remove_vm_checkpoint
    remove_vm_dvd_drive
    remove_vm_hard_disk_drive
    remove_vm_network_adapter
    remove_vm_switch
    rename_vm_network_adapter
    rename_vm_switch
    resize_vhd
    restart_scvmm_vm
    restart_vm
    revoke_scvmm_ip_address
    set_cluster_virtual_machine_role_auto_failback
    set_cluster_virtual_machine_role_owner_nodes
    set_scvmm_vm
    set_scvmm_vm_network_adapter
    set_vm
    set_vm_bios
    set_vm_com_port
    set_vm_dvd_drive
    set_vm_firmware
    set_vm_floppy_disk_drive
    set_vm_hard_disk_drive
    set_vm_key_protector
    set_vm_network_adapter
    set_vm_network_adapter_vlan
    set_vm_security
    set_vm_switch
    start_scvmm_vm
    start_vm
    stop_scvmm_vm
    stop_vm
  ].freeze

  REQUESTS.each { |name| request name }
end
