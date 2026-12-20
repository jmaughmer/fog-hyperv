#!/usr/bin/env bash
# Live check of SCVMM host edits: adapters and disks, through PUT /v2/hosts.
#
#   AFTER_PLACED="$PWD/test/recapture/scvmm_edit_check.sh" bash test/recapture/vm_lifecycle.sh
#
# vm_lifecycle.sh creates one scratch VM, sources this file, and removes the VM
# again. BASELINE=1 runs cases 0 to 5 only, for a build without the one-call
# edit. Output lines that start with PASS, FAIL, TIME, LINK, NOTE or SCVMM-EDIT-CHECK
# carry no lab names or addresses and may be copied into a report. Others may not.
[[ -n ${HOST_ID:-} && -n ${SCVMM_ROW_ID:-} ]] || { echo "run this through vm_lifecycle.sh (AFTER_PLACED)" >&2; exit 2; }

PASSES=0; FAILS=0; GIB=1073741824

check() { # check <what> <expected> <actual>
  if [[ $2 == "$3" ]]; then PASSES=$((PASSES + 1)); echo "PASS $1"
  else FAILS=$((FAILS + 1)); echo "FAIL $1 (expected: $2; got: $3)"; fi
}

detail() { echo "DETAIL (not for a report): $(tr '\n' ' ' <<<"$ANSWER" | head -c 600)"; }
finish() { echo "SCVMM-EDIT-CHECK passed=$PASSES failed=$FAILS"; [[ $FAILS == 0 ]]; }

link_time() { # the TCP connect time from the Foreman host to the VMM server
  ssh -o BatchMode=yes "$SBX_SSH" "curl -s -o /dev/null -m 20 -w '%{time_connect}' 'http://$SCVMM_SERVER_FQDN:5985/wsman'" || true
}

read_machine() { # sets MACHINE: one NIC, DISK or CPU line per device, as SCVMM reports it
  MACHINE=$(scvmm_winrm 180 "
Import-Module '$module'
\$s = Get-SCVMMServer -ComputerName localhost -TCPPort 8100 -ErrorAction Stop
\$v = Get-SCVirtualMachine -VMMServer \$s -ID '$SCVMM_ROW_ID'
foreach (\$a in @(Get-SCVirtualNetworkAdapter -VM \$v -VMMServer \$s)) { Write-Output ('NIC ' + \$a.ID + ' ' + \$a.MACAddressType + ' ' + \$a.MACAddress) }
\$i = 0
foreach (\$d in @(Get-SCVirtualDiskDrive -VM \$v -VMMServer \$s)) { \$sz = if (\$d.VirtualHardDisk.MaximumSize) { \$d.VirtualHardDisk.MaximumSize } else { \$d.VirtualHardDisk.Size }; Write-Output ('DISK ' + \$d.ID + ' ' + \$d.Lun + ' ' + \$sz + ' ' + \$i); \$i++ }
Write-Output ('CPU ' + \$v.CPUCount)
" | tr -d '\r' | grep -E '^(NIC|DISK|CPU) ' | sort)
}

count() { grep -c "^$1 " <<<"$MACHINE" || true; }
new_mac() { printf '02:%02x:%02x:%02x:%02x:%02x' $((RANDOM % 256)) $((RANDOM % 256)) $((RANDOM % 256)) $((RANDOM % 256)) $((RANDOM % 256)); }
disk_at() { awk -v lun="$1" '$1 == "DISK" && $3 == lun { print $2 }' <<<"$MACHINE"; }
disk_row() { awk -v lun="$1" '$1 == "DISK" && $3 == lun { print $5 }' <<<"$MACHINE"; }
disk_size() { awk -v lun="$1" '$1 == "DISK" && $3 == lun { print $4 }' <<<"$MACHINE"; }

read_rows() { # sets ROWS: <Foreman interface id> <Foreman MAC> <SCVMM adapter id or none>
  local id mac sid
  ROWS=$(api "$FORMAN_API/v2/hosts/$HOST_ID" | jq -r '.interfaces | sort_by([(.primary | not), .id])[] | "\(.id) \(.mac // "none")"' | tr -d '\r' \
    | while read -r id mac; do
        sid=$(awk -v want="$(tr -d ':-' <<<"$mac" | tr 'A-F' 'a-f')" \
          '$1 == "NIC" { got = tolower($4); gsub(/[:-]/, "", got); if (got == want) print $2 }' <<<"$MACHINE" | head -1)
        echo "$id $mac ${sid:-none}"
      done)
}

check_macs() { # check_macs <case> <adapters>: every adapter Static, every MAC the one Foreman holds
  read_machine; read_rows
  check "$1: the machine has $2 adapters" "$2" "$(count NIC)"
  check "$1: every adapter is Static" "$2" "$(grep -c '^NIC [^ ]* Static ' <<<"$MACHINE" || true)"
  check "$1: every Foreman interface matches an adapter by MAC" "$2" "$(grep -vc ' none$' <<<"$ROWS" || true)"
}

save() { request "$1" PUT "" "{\"host\": $2}"; } # save <case> <host json>

request() { # request <case> <method> <path below the host> <json>: sets CODE, TIME and ANSWER
  local out
  out=$(api -w '\nCODE=%{http_code} TIME=%{time_total}' -X "$2" "$FORMAN_API/v2/hosts/$HOST_ID$3" -d "$4")
  ANSWER=${out%$'\n'CODE=*}
  CODE=$(sed -n 's/^CODE=\([0-9]*\) TIME=.*/\1/p' <<<"$out" | tail -1)
  TIME=$(sed -n 's/^CODE=[0-9]* TIME=\([0-9.]*\).*/\1/p' <<<"$out" | tail -1)
  echo "TIME $1: $TIME s (HTTP $CODE)"
}

accepted() {
  check "$1: the save is accepted" "2xx" "${CODE:0:1}xx"
  [[ $CODE == 2* ]] || detail
}

refused() { # refused <case> <text the answer must carry>
  local said=no
  [[ $CODE == 2* ]] && said="HTTP $CODE"
  [[ $said == no ]] && grep -q "$2" <<<"$ANSWER" && said=yes
  check "$1: the save is refused and says '$2'" yes "$said"
  [[ $said == yes ]] || detail
}

unchanged() { # unchanged <case> <machine before>
  read_machine
  check "$1: the machine did not change" same "$([[ $MACHINE == "$2" ]] && echo same || echo changed)"
}

existing() { # existing <row number> [new mac]: the JSON of an adapter that stays
  local id sid
  read -r id _ sid <<<"$(sed -n "${1}p" <<<"$ROWS")"
  jq -nc --argjson id "$id" --arg sid "$sid" --arg net "$VMNET_ID" --arg mac "${2:-}" \
    '{ id: $id, compute_attributes: { identity: $sid, vm_network_id: $net } } + (if $mac == "" then {} else { mac: $mac } end)'
}

removed() { # removed <row number>: the JSON of an adapter to remove
  local id sid
  read -r id _ sid <<<"$(sed -n "${1}p" <<<"$ROWS")"
  jq -nc --argjson id "$id" --arg sid "$sid" '{ id: $id, _destroy: "1", compute_attributes: { identity: $sid } }'
}

added() { jq -nc --arg mac "$1" --arg net "$VMNET_ID" '{ mac: $mac, compute_attributes: { vm_network_id: $net } }'; }
disk() { jq -nc --arg name "$TAG-lun$1" --argjson lun "$1" --argjson size "$2" '{ name: $name, bus: 0, lun: $lun, size: $size }'; }
nics() { printf '%s\n' "$@" | jq -sc 'to_entries | map({ (.key | tostring): .value }) | add'; }
body() { # body <interfaces json or {}> <compute_attributes json>
  jq -nc --argjson nics "$1" --argjson compute "$2" \
    '{ compute_attributes: $compute } + (if $nics == {} then {} else { interfaces_attributes: $nics } end)'
}
volumes() { nics "$@" | jq -c '{ volumes_attributes: . }'; }

echo "LINK before: $(link_time) s to open one connection (about 0.85 with shaping on)"
if [[ $(jq -r '.fabric.ip_pools | length' <<<"$FABRIC_BEFORE") != 0 ]]; then
  echo "NOTE this lab has an IP pool: also do the IP pool case in the review document"
fi

# --- 0. the machine as created ---------------------------------------------------
check_macs "case 0, created" 1
DISKS=$(count DISK)
if [[ $FAILS != 0 ]]; then echo "NOTE the created machine is already wrong; no edit was tried"; finish; return 1; fi

# --- 1. three adapters and two disks in one save ---------------------------------
save "case 1, add 3 adapters and 2 disks" \
  "$(body "$(nics "$(added "$(new_mac)")" "$(added "$(new_mac)")" "$(added "$(new_mac)")")" "$(volumes "$(disk 20 $GIB)" "$(disk 21 $GIB)")")"
accepted "case 1"
check_macs "case 1" 4
check "case 1: the machine has two more disks" $((DISKS + 2)) "$(count DISK)"
if [[ $FAILS != 0 ]]; then echo "NOTE case 1 failed, so the later cases cannot run"; finish; return 1; fi

# --- 2. a save that changes nothing ----------------------------------------------
BEFORE=$MACHINE
save "case 2, no change" "$(body "$(nics "$(existing 1)" "$(existing 2)" "$(existing 3)" "$(existing 4)")" '{}')"
accepted "case 2"
unchanged "case 2" "$BEFORE"

# --- 3. four changed adapters ----------------------------------------------------
save "case 3, change 4 adapters" "$(body "$(nics "$(existing 1 "$(new_mac)")" "$(existing 2 "$(new_mac)")" \
  "$(existing 3 "$(new_mac)")" "$(existing 4 "$(new_mac)")")" '{}')"
accepted "case 3"
check_macs "case 3" 4
check "case 3: all four MAC addresses changed" 0 "$(grep '^NIC' <<<"$BEFORE" | awk '{ print $4 }' | grep -cFf - <<<"$MACHINE" || true)"

# --- 4. a larger disk as the only change -----------------------------------------
# The row carries the disk's own position, as the form does: the size is then the
# only difference that Foreman can see.
grown() { jq -nc --arg id "$(disk_at 20)" --argjson size "$1" '{ id: $id, size: $size }'; }
save "case 4, grow 1 disk" "$(body '{}' "$(jq -nc --arg row "$(disk_row 20)" --argjson disk "$(grown $((2 * GIB)))" \
  '{ volumes_attributes: { ($row): $disk } }')")"
accepted "case 4"
read_machine
check "case 4: the disk is 2 GiB" $((2 * GIB)) "$(disk_size 20)"

# --- 5. remove, add, change and grow together ------------------------------------
save "case 5, mixed edit" "$(body "$(nics "$(existing 1)" "$(existing 2 "$(new_mac)")" "$(removed 4)" "$(added "$(new_mac)")")" \
  "$(volumes "$(grown $((3 * GIB)))" "$(jq -nc --arg id "$(disk_at 21)" '{ id: $id, _delete: "1" }')")")"
accepted "case 5"
check_macs "case 5" 4
check "case 5: one disk is gone" $((DISKS + 1)) "$(count DISK)"
check "case 5: the other disk is 3 GiB" $((3 * GIB)) "$(disk_size 20)"

if [[ ${BASELINE:-0} != 1 ]]; then
  # --- 6. an adapter without a MAC: refused, and the CPU change is not written ---
  BEFORE=$MACHINE
  CPUS=$(awk '$1 == "CPU" { print $2 }' <<<"$MACHINE")
  save "case 6, adapter without a MAC" \
    "$(body "$(nics "$(jq -nc --arg net "$VMNET_ID" '{ compute_attributes: { vm_network_id: $net } }')")" "{\"processor_count\": $((CPUS + 1))}")"
  refused "case 6" "needs a MAC address"
  unchanged "case 6" "$BEFORE"

  # --- 7. a smaller disk: refused, and the adapter in the same save stays --------
  save "case 7, shrink a disk" "$(body "$(nics "$(removed 4)")" "$(volumes "$(grown $GIB)")")"
  refused "case 7" "Shrinking"
  unchanged "case 7" "$BEFORE"

  # --- 8. a step that fails on the server: named, and a repeat is safe -----------
  save "case 8, disk on a used LUN" "$(body "$(nics "$(removed 4)")" "$(volumes "$(disk 20 $GIB)")")"
  refused "case 8" "add_disk"
  read_machine
  check "case 8: the adapter removal before the failed step was made" 3 "$(count NIC)"
  check "case 8: no disk was added" $((DISKS + 1)) "$(count DISK)"
  save "case 8, repeat on a free LUN" "$(body "$(nics "$(removed 4)")" "$(volumes "$(disk 22 $GIB)")")"
  accepted "case 8 repeat"
  check_macs "case 8 repeat" 3
  check "case 8 repeat: the disk was added" $((DISKS + 2)) "$(count DISK)"

  # --- 8b, 8c. an interface named by its Foreman id alone, no compute attributes ---
  foreman_id() { sed -n "${1}p" <<<"$ROWS" | cut -d' ' -f1; }
  by_id() { jq -nc --argjson id "$(foreman_id "$1")" --argjson row "$2" '{ interfaces_attributes: { "0": ({ id: $id } + $row) } }'; }
  save "case 8b, remove by Foreman id" "$(by_id 3 '{ "_destroy": true }')"
  accepted "case 8b"
  check_macs "case 8b" 2
  save "case 8c, new MAC by Foreman id" "$(by_id 2 "{ \"mac\": \"$(new_mac)\" }")"
  accepted "case 8c"
  check_macs "case 8c" 2

  # --- 8d. a disk removed with the flag of a JSON client ---------------------------
  save "case 8d, remove a disk with true" \
    "$(body '{}' "$(volumes "$(jq -nc --arg id "$(disk_at 22)" '{ id: $id, _delete: true }')")")"
  accepted "case 8d"
  read_machine
  check "case 8d: one disk is gone" $((DISKS + 1)) "$(count DISK)"
  check "case 8d: it is the right one" "" "$(disk_at 22)"

  # --- 8e to 8h. Foreman's own interface API -----------------------------------------
  interface() { jq -nc --argjson row "$1" '{ interface: $row }'; }
  newest() { sed 's/ .*//' <<<"$ROWS" | sort -n | tail -1; }
  request "case 8e, add through the interface API" POST /interfaces "$(interface "$(added "$(new_mac)")")"
  accepted "case 8e"
  check_macs "case 8e" 3
  request "case 8f, new MAC through the interface API" PUT "/interfaces/$(newest)" "$(interface "{ \"mac\": \"$(new_mac)\" }")"
  accepted "case 8f"
  check_macs "case 8f" 3
  request "case 8g, remove through the interface API" DELETE "/interfaces/$(newest)" '{}'
  accepted "case 8g"
  check_macs "case 8g" 2
  BEFORE=$MACHINE
  PRIMARY=$(api "$FORMAN_API/v2/hosts/$HOST_ID" | jq -r '.interfaces[] | select(.primary) | .id' | tr -d '\r')
  request "case 8h, remove the primary interface" DELETE "/interfaces/$PRIMARY" '{}'
  refused "case 8h" "cannot be removed"
  unchanged "case 8h" "$BEFORE"

  # --- 9. a running machine keeps its MAC ----------------------------------------
  wait_status() { local n; for n in $(seq 1 30); do [[ $(vm_status "$TAG") =~ ^($1)$ ]] && return 0; sleep 10; done; return 1; }
  api -X PUT "$FORMAN_API/v2/hosts/$HOST_ID/power" -d '{"power_action":"start"}' >/dev/null
  if wait_status 'Running'; then
    read_machine; BEFORE=$MACHINE
    save "case 9, new MAC while running" "$(body "$(nics "$(existing 1 "$(new_mac)")")" '{}')"
    refused "case 9" "Stop the virtual machine"
    unchanged "case 9" "$BEFORE"
    api -X PUT "$FORMAN_API/v2/hosts/$HOST_ID/power" -d '{"power_action":"stop"}' >/dev/null
    wait_status 'Off|PowerOff|Stopped' || echo "NOTE the machine did not stop in 5 minutes; check the teardown lines"
  else
    check "case 9: the machine starts" Running "$(vm_status "$TAG")"
  fi
fi

echo "LINK after: $(link_time) s"
finish
