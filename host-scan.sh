# shellcheck shell=sh
# host-scan.sh — read-only overview of the Unraid host, run on the host itself
# (nsenter into PID 1, so every command is the host's own binary: GNU grep,
# zpool, mdcmd, ...). Plain sh: it is passed to `sh -c`.
#
# One ::KEY::value line per item. Values that span several lines are joined
# with "|" so the whole value stays on its ::KEY:: line; lists use ",".
#
# It runs rarely (boot, a request while debugging), so it reads what it needs
# even from sleeping disks: SMART and every btrfs filesystem wake them. SMART
# comes first and runs for all disks at once, so they spin up together and
# not one after the other (that alone could take minutes). Share names come
# from Unraid's state in RAM, not from a listing of /mnt/user. SCAN_ROOT
# prefixes the Unraid state files for tests; on the host it is empty.
# "a,b," from the files <dir>/*.<ext>, without the extension.
names() {
  for f in "$1"/*."$2"; do
    [ -e "$f" ] || continue
    f=${f##*/}
    printf "%s," "${f%."$2"}"
  done
}

echo "::VERSION::$(grep -oP "(?<=version=\")[^\"]+" /etc/unraid-version 2>/dev/null)"
echo "::HOSTNAME::$(hostname)"
echo "::CPU::$(grep -m1 "model name" /proc/cpuinfo 2>/dev/null | cut -d: -f2 | xargs)"
echo "::RAM::$(free -h 2>/dev/null | awk "/Mem:/{print \$2}")"
echo "::UPTIME::$(uptime -p 2>/dev/null || uptime | sed "s/.*up /up /" | sed "s/,.*load.*//")"
echo "::NETNS::$(readlink /proc/self/ns/net 2>/dev/null)"

if command -v smartctl >/dev/null 2>&1; then
  # Per disk "name:model:health:key=value …" with the counters that predict a
  # failure; "name:unavailable" when a device has no SMART (USB flash drive).
  # Shown by host-status; disks that are not healthy also in CLAUDE.md.
  # Physical devices only: zvols (zd*), loop, md and the like have no
  # /sys/block/<name>/device.
  disks=$(lsblk -dno NAME,TYPE 2>/dev/null | awk '$2 == "disk" {print $1}' | while read -r d; do
    [ -e "${SCAN_ROOT:-}/sys/block/$d/device" ] && echo "$d"; done)
  # A failing disk can block smartctl for minutes; the scan has its own limit.
  to=""; command -v timeout >/dev/null 2>&1 && to="timeout 90"
  smart=""
  if t=$(mktemp -d 2>/dev/null); then
    for d in $disks; do $to smartctl -i -H -A "/dev/$d" > "$t/$d" 2>/dev/null & done
    wait
    for d in $disks; do
      smart="$smart$(awk -v d="$d" '
        BEGIN { health = "" }
        /^(Device Model|Model Number|Product):/ { m = $0; sub(/^[^:]*:[ \t]*/, "", m); model = m }
        /overall-health self-assessment test result:/ || /^SMART Health Status:/ { h = $0; sub(/^[^:]*:[ \t]*/, "", h); gsub(/[:|]/, " ", h); health = h }
        $1 ~ /^[0-9]+$/ && NF >= 10 { raw[$2] = $10 }
        /^Critical Warning:/ { kv = kv " crit_warn=" $NF }
        /^Percentage Used:/ { kv = kv " used=" $NF }
        /^Media and Data Integrity Errors:/ { v = $NF; gsub(/,/, "", v); kv = kv " media_err=" v }
        /^Temperature:/ { kv = kv " temp=" $2 }
        /^Power On Hours:/ { v = $NF; gsub(/,/, "", v); kv = kv " hours=" v }
        END {
          split("Reallocated_Sector_Ct=realloc Current_Pending_Sector=pending Offline_Uncorrectable=offline_unc UDMA_CRC_Error_Count=crc Temperature_Celsius=temp Power_On_Hours=hours", map, " ")
          for (i = 1; i in map; i++) { split(map[i], p, "="); if (p[1] in raw) kv = kv " " p[2] "=" raw[p[1]] }
          if (model == "" && health == "" && kv == "") { printf "%s:unavailable", d; exit }
          gsub(/[:|]/, " ", model)
          printf "%s:%s:%s:%s", d, model, (health == "" ? "unknown" : health), substr(kv, 2)
        }' "$t/$d")|"
    done
    rm -rf "$t"
  fi
  echo "::SMART::$smart"
fi

if command -v zpool >/dev/null 2>&1; then
  echo "::ZFS_POOLS::$(zpool list -Ho name,size,alloc,free,health 2>/dev/null | tr "\n" "|")"
  echo "::ZFS_DATASETS::$(zfs list -Ho name,used,avail,mountpoint 2>/dev/null | head -30 | tr "\n" "|")"
  # -t: snapshots inherit the property and would be listed too.
  echo "::ZFS_ENCRYPTED::$(zfs get -Ho name,value encryption -t filesystem,volume 2>/dev/null | grep -v "off$" | awk "{print \$1}" | tr "\n" ",")"
  # Vdevs, errors, scrub state; shown by host-status, not in CLAUDE.md.
  echo "::ZFS_STATUS::$(zpool status 2>/dev/null | tr "\n" "|")"
fi
if command -v btrfs >/dev/null 2>&1; then
  # Every btrfs filesystem, also unmounted ones (an unassigned disk); this
  # reads every block device. Loop-backed images (docker.img, libvirt.img)
  # are filtered out later.
  echo "::BTRFS::$(btrfs filesystem show 2>/dev/null | tr "\n" "|")"
fi
echo "::ARRAY_STATE::$(mdcmd status 2>/dev/null | grep -E "^mdState=|^mdNumDisks=" | tr "\n" "|")"
# Parity check progress and per-slot device, status and error count (md
# driver state, no disk access); shown by host-status. Empty slots dropped.
echo "::ARRAY_DETAIL::$(mdcmd status 2>/dev/null | grep -E "^(mdResync|mdResyncPos|mdResyncSize|mdResyncAction|rdevName\.[0-9]+|rdevStatus\.[0-9]+|rdevNumErrors\.[0-9]+)=" | grep -v "=$" | tr "\n" "|")"
# Share names from emhttp's state file (RAM); before emhttp has written it,
# from the share configs on the flash drive. Both name the same shares.
shares=$(sed -n 's/^\["\{0,1\}\([^]"]*\)"\{0,1\}\]$/\1/p' "${SCAN_ROOT:-}/var/local/emhttp/shares.ini" 2>/dev/null)
[ -n "$shares" ] || shares=$(names "${SCAN_ROOT:-}/boot/config/shares" cfg | tr "," "\n")
echo "::SHARES::$(printf "%s\n" "$shares" | sed "/^$/d" | tr "\n" ",")"
echo "::POOLS::$(names /boot/config/pools cfg)"

if command -v virsh >/dev/null 2>&1; then
  # name:state per VM (names may contain spaces, states never contain ":").
  echo "::VMS::$(virsh list --all --name 2>/dev/null | grep -v "^$" | while IFS= read -r vm; do echo "$vm:$(virsh domstate "$vm" 2>/dev/null)"; done | tr "\n" "|")"
fi

echo "::PLUGINS::$(names /boot/config/plugins plg)"
# User Scripts plugin: one folder per script, optional name and description files.
# Emits folder:display-name:description per script.
echo "::USERSCRIPTS::$(for d in /boot/config/plugins/user.scripts/scripts/*/; do [ -d "$d" ] || continue; f=$(basename "$d"); n=$(head -c 80 "$d/name" 2>/dev/null | tr -d "\n|:"); printf "%s:%s:%s\n" "$f" "${n:-$f}" "$(head -c 120 "$d/description" 2>/dev/null | tr "\n|" "  ")"; done | tr "\n" "|")"
echo "::NETWORK::$(ip -br addr show 2>/dev/null | grep -v "^lo " | awk "{print \$1,\$2,\$3}" | tr "\n" ",")"
