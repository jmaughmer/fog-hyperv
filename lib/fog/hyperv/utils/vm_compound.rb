# frozen_string_literal: true

require 'fog/hyperv/utils/ps_quote'

module Fog
  module Hyperv
    module Utils
      # The compound create: the checks before anything is sent, the script, and the answer. The
      # script tracks its step, so an error names the step and the machine id for the rollback.
      module VmCompound
        VLAN_MODES = %w[Access Trunk Untagged].freeze
        MAC_SHAPE = /\A(?:[0-9A-Fa-f]{2}[:-]?){5}[0-9A-Fa-f]{2}\z/
        DISK_EXTENSIONS = %w[.vhdx .vhd].freeze
        # The Set-VM switches: dynamic memory is a SWITCH —
        # -DynamicMemory/-StaticMemory — never a value parameter (that spelling
        # belongs to Set-VMMemory).
        SET_VM_MEMORY_SWITCHES = { true => '-DynamicMemory', false => '-StaticMemory' }.freeze
        AUTO_START_ACTIONS = %w[Nothing StartIfRunning Start].freeze
        AUTO_STOP_ACTIONS = %w[TurnOff Save ShutDown].freeze

        module_function

        # Validate + normalize the caller's keys into the plain hash the
        # composer reads. computer_name is NOT a vm key — the request routes it.
        def normalize!(attrs)
          vm = compound_scalars!(attrs)
          compound_memory!(vm)
          compound_firmware!(vm)
          vm[:adapters] = Array(attrs[:network_adapters]).map { |nic| compound_nic!(nic) }
          vm[:disks] = Array(attrs[:hard_drives]).map { |disk| compound_disk!(disk) }
          vm[:cluster_role] = compound_bool!(attrs[:cluster_role] || false, 'cluster_role')
          failback = attrs[:auto_failback].nil? ? nil : compound_bool!(attrs[:auto_failback], 'auto_failback')
          if failback && !vm[:cluster_role]
            raise ArgumentError,
                  'auto_failback requires cluster_role: true — a failback setting needs a role'
          end

          vm[:auto_failback] = failback
          vm[:start] = compound_bool!(attrs[:start] || false, 'start')
          vm
        end

        def build_create_script(spec)
          <<~PS
            $fogStep = 'create'
            $fogVM = $null
            $fogRoleAdded = $false
            try {
              #{leg tpm_preflight_lines(spec)}
              $fogStep = 'create'
              $fogVM = New-VM -Name #{q(spec[:name])} -Path #{q(spec[:path])} -Generation #{spec[:generation]} -NoVHD#{leg boot_device_arg(spec)}
              $fogStep = 'settings'
              #{leg settings_line(spec)}
              #{leg processor_line(spec)}
              $fogStep = 'firmware'
              #{leg firmware_line(spec)}
              $fogStep = 'tpm'
              #{leg tpm_line(spec)}
              $fogStep = 'adapters'
              #{leg adapter_lines(spec)}
              $fogStep = 'disks'
              #{leg disk_lines(spec)}
              $fogStep = 'role'
              #{leg role_lines(spec)}
              $fogStep = 'start'
              #{leg start_line(spec)}
              $fogStep = 'answer'
              $fogNicFields = @('Id', 'Name', 'SwitchName', 'MacAddress', 'DynamicMacAddressEnabled', 'IsLegacy')
              $fogDiskFields = @('Id', 'Name', 'Path', 'ControllerType', 'ControllerNumber', 'ControllerLocation')
              $fogOut = [PSCustomObject]@{
                vm = $fogVM | Select-Object Id, Name, State
                network_adapters = @($fogVM | Get-VMNetworkAdapter | Select-Object $fogNicFields)
                hard_drives = @($fogVM | Get-VMHardDiskDrive | Select-Object $fogDiskFields)
                role_added = $fogRoleAdded
              }
              ConvertTo-Json -Compress -Depth 4 -InputObject $fogOut
            } catch {
              $fogMsg = if ($_.Exception.Message) { $_.Exception.Message } else { "$_" }
              ConvertTo-Json -Compress -InputObject ([PSCustomObject]@{ error = 'FOG_ERROR'; step = $fogStep; vm_id = $(if ($fogVM) { [string]$fogVM.Id } else { '' }); message = $fogMsg })
            }
          PS
        end

        # The answer, or the structured FOG_ERROR, whose vm_id the caller uses for the rollback.
        def parse_answer(stdout)
          Fog::Hyperv.decode_json_body!(stdout, 'the compound create', shape: :object)
        end

        # --- the legs -----------------------------------------------------------

        # One text of a part of the script, which is a String or an Array of lines.
        def leg(value)
          Array(value).join("\n")
        end

        def boot_device_arg(spec)
          spec[:boot_device] ? " -BootDevice #{q(spec[:boot_device])}" : ''
        end

        def settings_line(spec)
          args = []
          args << "-ProcessorCount #{spec[:processor_count]}" if spec[:processor_count]
          args << "-MemoryStartupBytes #{spec[:memory_startup]}" if spec[:memory_startup]
          args << SET_VM_MEMORY_SWITCHES[true] if spec[:dynamic_memory_enabled]
          args << SET_VM_MEMORY_SWITCHES[false] if spec[:dynamic_memory_enabled] == false
          args << "-MemoryMinimumBytes #{spec[:memory_minimum]}" if spec[:memory_minimum]
          args << "-MemoryMaximumBytes #{spec[:memory_maximum]}" if spec[:memory_maximum]
          args << "-Notes #{q(spec[:notes])}" unless spec[:notes].nil?
          args << "-AutomaticStartAction #{spec[:automatic_start_action]}" if spec[:automatic_start_action]
          args << "-AutomaticStopAction #{spec[:automatic_stop_action]}" if spec[:automatic_stop_action]
          return '' if args.empty?

          "$null = $fogVM | Set-VM #{args.join ' '}"
        end

        def processor_line(spec)
          return '' unless spec[:expose_virtualization_extensions] == true

          '$null = $fogVM | Set-VMProcessor -ExposeVirtualizationExtensions $true'
        end

        # Hyper-V turns Secure Boot on for a new generation 2 machine, so false has to say Off.
        def firmware_line(spec)
          return '' if spec[:firmware_secure_boot].nil? || spec[:generation] != 2
          return '$null = $fogVM | Set-VMFirmware -EnableSecureBoot Off' unless spec[:firmware_secure_boot]

          template = spec[:secure_boot_template] ? " -SecureBootTemplate #{q(spec[:secure_boot_template])}" : ''
          # The OnOffState value, never a bare boolean: the parameter is the
          # enum the cmdlet's binder converts.
          "$null = $fogVM | Set-VMFirmware -EnableSecureBoot On#{template}"
        end

        def tpm_preflight_lines(spec)
          return '' unless spec[:tpm_enabled] == true

          <<~PS.strip
            $fogStep = 'tpm_preflight'
            if (@(Get-Command -Name 'Enable-VMTPM','Set-VMKeyProtector' -ErrorAction SilentlyContinue).Count -lt 2) {
              throw 'This Hyper-V host does not support virtual TPM (Enable-VMTPM or Set-VMKeyProtector is unavailable)'
            }
            if (Get-Command Get-HgsClientConfiguration -ErrorAction SilentlyContinue) {
              $fogHgs = Get-HgsClientConfiguration -ErrorAction SilentlyContinue
              if ($null -ne $fogHgs -and [string]$fogHgs.Mode -eq 'HostGuardianService' -and -not $fogHgs.IsHostGuarded) {
                throw "This Hyper-V host cannot enable virtual TPM: Host Guardian Service attestation is not passing ($($fogHgs.AttestationStatus))"
              }
            }
          PS
        end

        def tpm_line(spec)
          return '' unless spec[:tpm_enabled] == true

          <<~PS.strip
            $null = $fogVM | Set-VMKeyProtector -NewLocalKeyProtector
            $null = $fogVM | Enable-VMTPM
          PS
        end

        # The default NIC goes when the caller names adapters: the pre-created
        # one is a legacy adapter a Linux installer cannot see, and every
        # requested adapter carries its own intent.
        def adapter_lines(spec)
          return '' if spec[:adapters].empty?

          lines = [
            '$fogDefaultNics = @($fogVM | Get-VMNetworkAdapter)',
            'if ($fogDefaultNics.Count -gt 0) { $null = $fogDefaultNics | Remove-VMNetworkAdapter }'
          ]
          spec[:adapters].each do |nic|
            args = []
            args << "-Name #{q(nic[:name])}" if nic[:name]
            args << "-SwitchName #{q(nic[:switch_name])}" if nic[:switch_name]
            # -IsLegacy is a Boolean parameter, not a switch.
            args << '-IsLegacy $true' if nic[:is_legacy]
            args << "-StaticMacAddress #{q(nic[:static_mac_address])}" if nic[:static_mac_address]
            # The bare switch, never the value form: a piped command whose
            # switch takes a value fails the pipeline binder; the input object
            # binds to no parameter.
            suffix = args.empty? ? '' : " #{args.join(' ')}"
            lines << "$fogNic = $fogVM | Add-VMNetworkAdapter -Passthru#{suffix}"
            lines << vlan_line(nic) if nic[:vlan_mode]
          end
          lines
        end

        def vlan_line(nic)
          args = case nic[:vlan_mode]
                 when 'Access' then "-Access -VlanId #{nic[:vlan_id]}"
                 when 'Trunk' then "-Trunk -AllowedVlanIdList #{q(nic[:allowed_vlan_ids].join(','))} -NativeVlanId #{nic[:native_vlan_id]}"
                 else '-Untagged'
                 end
          "$null = $fogNic | Set-VMNetworkAdapterVlan #{args}"
        end

        def disk_lines(spec)
          spec[:disks].map do |disk|
            type = disk[:dynamic] ? '-Dynamic' : '-Fixed'
            [
              "$null = New-VHD -Path #{q(disk[:path])} -SizeBytes #{disk[:size_bytes]} #{type}",
              "$null = $fogVM | Add-VMHardDiskDrive -Path #{q(disk[:path])}"
            ]
          end.flatten
        end

        # The add is proven by reading the group back, not by the absence of an error.
        def role_lines(spec)
          return '' unless spec[:cluster_role]

          lines = ['$null = Add-ClusterVirtualMachineRole -VMId $fogVM.Id']
          unless spec[:auto_failback].nil?
            lines += [
              '$fogGroup = @(Get-ClusterGroup -VMId $fogVM.Id) | Select-Object -First 1',
              "if ($null -eq $fogGroup) { throw 'the role read answered no group after the add' }",
              "$fogGroup.AutoFailbackType = #{spec[:auto_failback] ? 1 : 0}"
            ]
          end
          role_check = if spec[:auto_failback].nil?
                         '$fogRoleCheck = @(Get-ClusterGroup -VMId $fogVM.Id) | Select-Object -First 1'
                       else
                         '$fogRoleCheck = $fogGroup'
                       end
          lines + [
            role_check,
            "$fogRoleOk = ($null -ne $fogRoleCheck) -and ([string]$fogRoleCheck.GroupType -eq 'VirtualMachine')",
            "if (-not $fogRoleOk) { throw 'the clustered role is not proven after the add' }",
            '$fogRoleAdded = $true'
          ]
        end

        def start_line(spec)
          spec[:start] ? '$null = Start-VM -VM $fogVM' : ''
        end

        # --- the validators -----------------------------------------------------

        def compound_scalars!(attrs)
          vm = {}
          vm[:name] = compound_text!(attrs[:name], 'name')
          vm[:path] = compound_text!(attrs[:path], 'path')
          vm[:generation] = compound_generation!(attrs[:generation])
          vm[:processor_count] = compound_whole_int!(attrs[:processor_count], 'processor_count', positive: true)
          vm[:memory_startup] = compound_whole_int!(attrs[:memory_startup], 'memory_startup', positive: true)
          vm[:dynamic_memory_enabled] =
            attrs[:dynamic_memory_enabled].nil? ? nil : compound_bool!(attrs[:dynamic_memory_enabled], 'dynamic_memory_enabled')
          vm[:memory_minimum] = compound_whole_int!(attrs[:memory_minimum], 'memory_minimum')
          vm[:memory_maximum] = compound_whole_int!(attrs[:memory_maximum], 'memory_maximum')
          vm[:notes] = attrs[:notes]&.to_s
          vm[:automatic_start_action] = compound_action!(attrs[:automatic_start_action], 'automatic_start_action',
                                                         AUTO_START_ACTIONS)
          vm[:automatic_stop_action] = compound_action!(attrs[:automatic_stop_action], 'automatic_stop_action',
                                                        AUTO_STOP_ACTIONS)
          vm[:expose_virtualization_extensions] =
            if attrs[:expose_virtualization_extensions].nil?
              nil
            else
              compound_bool!(attrs[:expose_virtualization_extensions], 'expose_virtualization_extensions')
            end
          vm[:boot_device] = attrs[:boot_device]&.to_s
          vm[:firmware_secure_boot] =
            attrs[:firmware_secure_boot].nil? ? nil : compound_bool!(attrs[:firmware_secure_boot], 'firmware_secure_boot')
          template = attrs[:secure_boot_template]
          vm[:secure_boot_template] = template.nil? || template.to_s.strip.empty? ? nil : template.to_s
          vm[:tpm_enabled] = attrs[:tpm_enabled].nil? ? nil : compound_bool!(attrs[:tpm_enabled], 'tpm_enabled')
          vm
        end

        def compound_action!(value, name, allowed)
          return nil if value.nil? || value.to_s.empty?

          action = value.to_s
          raise ArgumentError, "#{name} #{value.inspect} is not one of #{allowed.join ', '}" unless allowed.include?(action)

          action
        end

        def compound_memory!(spec)
          if (spec[:memory_minimum] || spec[:memory_maximum]) && spec[:dynamic_memory_enabled] != true
            raise ArgumentError, 'memory_minimum/memory_maximum require dynamic_memory_enabled'
          end

          min = spec[:memory_minimum]
          max = spec[:memory_maximum]
          startup = spec[:memory_startup]
          raise ArgumentError, "memory_minimum #{min} exceeds memory_maximum #{max}" if min && max && min > max
          raise ArgumentError, "memory_startup #{startup} is below memory_minimum #{min}" if min && startup && min > startup
          raise ArgumentError, "memory_startup #{startup} exceeds memory_maximum #{max}" if max && startup && startup > max
        end

        def compound_firmware!(spec)
          gen2 = spec[:generation] == 2
          raise ArgumentError, 'secure boot requires a generation 2 machine' if spec[:firmware_secure_boot] == true && !gen2
          raise ArgumentError, 'a virtual TPM requires a generation 2 machine' if spec[:tpm_enabled] == true && !gen2
          return unless spec[:secure_boot_template]

          return if gen2 && spec[:firmware_secure_boot] == true

          raise ArgumentError,
                'secure_boot_template requires firmware_secure_boot on a generation 2 machine'
        end

        def compound_nic!(nic)
          raise ArgumentError, 'each network adapter must be a Hash' unless nic.is_a?(Hash)

          entry = {}
          entry[:name] = nic[:name].to_s if nic[:name]
          entry[:switch_name] = nic[:switch_name].to_s if nic[:switch_name]
          entry[:is_legacy] = compound_bool!(nic[:is_legacy], 'is_legacy') unless nic[:is_legacy].nil?
          mac = nic[:static_mac_address]
          entry[:static_mac_address] = compound_mac!(mac) unless mac.nil? || mac.to_s.strip.empty?
          entry.merge(compound_vlan!(nic))
        end

        def compound_vlan!(nic)
          mode = nic[:vlan_mode]
          return {} if mode.nil? || mode.to_s.strip.empty?

          mode = mode.to_s.capitalize
          unless VLAN_MODES.include?(mode)
            raise ArgumentError,
                  "vlan_mode #{nic[:vlan_mode].inspect} is not one of #{VLAN_MODES.join ', '} — private VLAN modes are an edit-time setting"
          end

          case mode
          when 'Access'
            { vlan_mode: mode, vlan_id: compound_vlan_id!(nic[:vlan_id], 'vlan_id') }
          when 'Trunk'
            { vlan_mode: mode, allowed_vlan_ids: compound_vlan_list!(nic[:allowed_vlan_ids]),
              native_vlan_id: compound_vlan_id!(nic[:native_vlan_id], 'native_vlan_id') }
          else
            { vlan_mode: mode }
          end
        end

        def compound_disk!(disk)
          raise ArgumentError, 'each hard drive must be a Hash' unless disk.is_a?(Hash)

          path = disk[:path].to_s.strip
          raise ArgumentError, 'each hard drive needs a path' if path.empty?
          unless DISK_EXTENSIONS.any? { |ext| path.downcase.end_with?(ext) }
            raise ArgumentError, "hard drive path #{path.inspect} is neither a .vhdx nor a .vhd file"
          end

          size = compound_whole_int!(disk[:size_bytes], 'size_bytes', positive: true)
          raise ArgumentError, 'each hard drive needs a positive size_bytes' if size.nil?

          dyn = disk[:dynamic]
          raise ArgumentError, 'dynamic must be a boolean' unless dyn.nil? || dyn == true || dyn == false

          { path: path, size_bytes: size, dynamic: dyn.nil? || dyn }
        end

        def compound_text!(value, name)
          text = value.to_s.strip
          raise ArgumentError, "new_vm_compound requires a #{name}" if text.empty?

          text
        end

        def compound_generation!(value)
          case value
          when nil, 1, '1', :BIOS then 1
          when 2, '2', :UEFI then 2
          else raise ArgumentError, "generation #{value.inspect} is not 1 or 2"
          end
        end

        def compound_bool!(value, name)
          return true if value == true
          return false if value == false

          raise ArgumentError, "#{name} must be a boolean"
        end

        def compound_whole_int!(value, name, positive: false)
          return nil if value.nil?

          int = begin
            value.is_a?(String) ? Integer(value, 10) : Integer(value)
          rescue ArgumentError, TypeError
            raise ArgumentError, "#{name} #{value.inspect} is not a whole number"
          end
          raise ArgumentError, "#{name} must be positive" if positive && int <= 0

          int
        end

        def compound_mac!(mac)
          text = mac.to_s.strip
          raise ArgumentError, "static_mac_address #{text.inspect} is not a MAC address" unless MAC_SHAPE.match?(text)

          text.gsub(/[:-]/, '')
        end

        def compound_vlan_id!(value, name)
          int = compound_whole_int!(value, name)
          raise ArgumentError, "#{name} is required" if int.nil?
          raise ArgumentError, "#{name} #{int} is outside the 802.1Q range (1..4094)" unless (1..4094).cover?(int)

          int
        end

        def compound_vlan_list!(list)
          raise ArgumentError, 'allowed_vlan_ids is required for a Trunk adapter' if list.nil?

          values = list.is_a?(Array) ? list : list.to_s.split(',')
          ids = values.map { |value| compound_vlan_id!(value, 'allowed_vlan_ids') }
          raise ArgumentError, 'allowed_vlan_ids is empty' if ids.empty?

          ids
        end

        def q(value)
          Fog::Hyperv::Utils::PsQuote.quote(value.to_s)
        end

        private_class_method :leg, :boot_device_arg, :settings_line, :processor_line, :firmware_line,
                             :tpm_preflight_lines, :tpm_line, :adapter_lines, :vlan_line, :disk_lines, :role_lines,
                             :start_line, :compound_scalars!, :compound_action!, :compound_memory!, :compound_firmware!,
                             :compound_nic!, :compound_vlan!, :compound_disk!, :compound_text!,
                             :compound_generation!, :compound_bool!, :compound_whole_int!,
                             :compound_mac!, :compound_vlan_id!, :compound_vlan_list!, :q
      end
    end
  end
end
