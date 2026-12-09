#!/usr/bin/env bash
# Sets the BMC of this host to the lab configuration, through /dev/ipmi0.
#
# The script reads each setting, changes it only if it is different, then
# reads it again. A setting that does not show the new value is a failure.
# With --check the script changes nothing and prints what it would change.
#
# Usage:
#   ipmi-apply.sh [--check] --lan on|off [--address A] [--netmask M]
#                 [--gateway G] [--lan-mode dedicated|keep]
#                 [--power-policy P] [--admin-id N] [--admin-name NAME]
#
# --lan on    The BMC answers on the network: static address, IPMI sessions
#             with the strongest cipher suite only, serial-over-LAN with
#             encryption.
# --lan off   The BMC is not for use on the network: no IPMI sessions, no
#             serial-over-LAN, and no IPv4 address where the firmware permits
#             that. The host can always reach its own BMC through /dev/ipmi0.
#
# Output, one line for each setting that is not already correct:
#   CHANGED <setting>: '<old>' -> '<new>'     (WOULD CHANGE with --check)
#   FAILED <setting>: ...
#   NOTE <text>
# The last line is "SUMMARY changed=<n> failed=<n>".
#
# Exit code 3: the script did all its work, but the BMC refused one or more
# settings. Exit code 1 or 2: the script stopped before the end (wrong
# arguments, no BMC, or an administrator slot with a different name).
#
# The password of the administrator account is not set here, so that it is
# never in a command line. See tasks/configure.yml.
export LC_ALL=C
set -u

check=false
lan=""
address=""
netmask=""
gateway=""
lan_mode=keep
power_policy=""
admin_id=2
admin_name=ADMIN

while [ $# -gt 0 ]; do
  case "$1" in
    --check) check=true ;;
    --lan) lan=$2; shift ;;
    --address) address=$2; shift ;;
    --netmask) netmask=$2; shift ;;
    --gateway) gateway=$2; shift ;;
    --lan-mode) lan_mode=$2; shift ;;
    --power-policy) power_policy=$2; shift ;;
    --admin-id) admin_id=$2; shift ;;
    --admin-name) admin_name=$2; shift ;;
    *) echo "FAILED arguments: unknown option '$1'"; exit 2 ;;
  esac
  shift
done

case "$lan" in on|off) ;; *) echo "FAILED arguments: give --lan on or --lan off"; exit 2 ;; esac
case "$lan_mode" in dedicated|keep) ;; *) echo "FAILED arguments: --lan-mode is dedicated or keep"; exit 2 ;; esac
command -v ipmitool >/dev/null 2>&1 || { echo "FAILED ipmitool: not installed"; exit 2; }
[ -e /dev/ipmi0 ] || { echo "FAILED /dev/ipmi0: this host has no BMC device"; exit 2; }

changed=0
failed=0

ipmi() { timeout 180 ipmitool "$@" 2>&1; }

# Prints the value of the first "Key   : value" line whose key is exactly $1.
field() {
  awk -v k="$1" '{
    i = index($0, ":"); if (i == 0) next
    key = substr($0, 1, i - 1); sub(/[ \t]+$/, "", key); sub(/^[ \t]+/, "", key)
    if (key == k) { v = substr($0, i + 1); sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v); print v; exit }
  }'
}

note() { echo "NOTE $*"; }

# ensure <setting> <wanted value> <reader function> <command to set it...>
#
# With soft=true the setting is one that some firmware does not permit, or
# applies only after more seconds than this script waits. Then a value that
# stays is a note, not a failure, and a --check run does not count it, because
# the result is not known before the try.
soft=false
ensure() {
  local name=$1 want=$2 reader=$3 cur out now tries
  shift 3
  cur=$($reader)
  [ "$cur" = "$want" ] && return 0
  if $check; then
    if $soft; then
      note "$name: is '$cur'. A run tries to set '$want'; some firmware does not permit that."
    else
      echo "WOULD CHANGE $name: '$cur' -> '$want'"
      changed=$((changed + 1))
    fi
    return 0
  fi
  out=$("$@" 2>&1 | tr '\n' ' ')
  # Some firmware shows a new value only after some seconds.
  tries=0
  while :; do
    now=$($reader)
    [ "$now" = "$want" ] && break
    tries=$((tries + 1))
    [ "$tries" -ge 6 ] && break
    sleep 2
  done
  if [ "$now" = "$want" ]; then
    echo "CHANGED $name: '$cur' -> '$want'"
    changed=$((changed + 1))
  elif $soft; then
    note "$name: the BMC still shows '$now' after the change to '$want'. Some firmware applies a change late and some does not permit it; the next run shows which."
  else
    echo "FAILED $name: wanted '$want', the BMC shows '$now' (before: '$cur'). Output of the command: $out"
    failed=$((failed + 1))
  fi
}

# ---------------------------------------------------------------- LAN channel
ch=""
for c in 1 2 3 4 5 6 7 8; do
  if ipmi channel info "$c" | field "Channel Medium Type" | grep -q "802.3"; then ch=$c; break; fi
done
[ -n "$ch" ] || { echo "FAILED lan channel: the BMC shows no LAN channel"; exit 1; }

lanp() { ipmi lan print "$ch"; }

# ------------------------------------------------------------------- accounts
# One administrator account. Each other user slot gets no access to the LAN
# channel, and its name is removed if the firmware permits that.
getaccess() { ipmi channel getaccess "$ch" "$1"; }

max_ids=$(ipmi user summary "$ch" | field "Maximum IDs")
case "$max_ids" in ''|*[!0-9]*) max_ids=10 ;; esac

r_admin_name() { getaccess "$admin_id" | field "User Name"; }
found_name=$(r_admin_name)
if [ "$found_name" != "$admin_name" ]; then
  echo "FAILED accounts: user slot $admin_id has the name '$found_name', not '$admin_name'. Nothing was changed."
  echo "SUMMARY changed=0 failed=1"
  exit 1
fi

r_admin_access() {
  local a; a=$(getaccess "$admin_id")
  echo "messaging=$(echo "$a" | field "IPMI Messaging") privilege=$(echo "$a" | field "Privilege Level") status=$(echo "$a" | field "Enable Status")"
}
set_admin_access() {
  ipmi user enable "$admin_id"
  ipmi channel setaccess "$ch" "$admin_id" callin=off ipmi=on link=off privilege=4
}
ensure "account $admin_name" "messaging=enabled privilege=ADMINISTRATOR status=enabled" r_admin_access set_admin_access

# A slot is closed when it has no privilege on the LAN channel. Some firmware
# keeps the "IPMI messaging" flag of a closed slot on, so the flag is not part
# of the test. Some firmware permits no change to a slot with a fixed name.
slot_state() {
  local a name priv
  a=$(getaccess "$1")
  name=$(echo "$a" | field "User Name")
  priv=$(echo "$a" | field "Privilege Level")
  case "$priv" in "NO ACCESS"|"Unknown (0x00)"|"") priv=none ;; esac
  echo "name='$name' privilege=$priv"
}
id=1
while [ "$id" -le "$max_ids" ]; do
  if [ "$id" -ne "$admin_id" ]; then
    slot_fixed=$(getaccess "$id" | field "Fixed Name")
    slot_name=$(getaccess "$id" | field "User Name")
    if [ "$slot_fixed" = "Yes" ]; then keep_name=$slot_name; soft=true; else keep_name=""; soft=false; fi
    r_slot() { slot_state "$id"; }
    close_slot() {
      ipmi channel setaccess "$ch" "$id" ipmi=off privilege=15
      ipmi user disable "$id"
      if [ "$slot_fixed" != "Yes" ] && [ -n "$slot_name" ]; then ipmi user set name "$id" ""; fi
    }
    ensure "user slot $id" "name='$keep_name' privilege=none" r_slot close_slot
    soft=false
  fi
  id=$((id + 1))
done

# ------------------------------------------------- authentication and ciphers
# IPMI 1.5 sessions: the firmware must keep one authentication type. MD5 is
# the only one that sends no clear password. Type NONE opens a session with no
# password at all.
r_auth() { lanp | awk -v l="$1" '$0 ~ ": *" l " +:" { v = $0; sub(/.*: */, "", v); sub(/[ \t]+$/, "", v); print v; exit }'; }
for level in Callback User Operator Admin; do
  r_auth_level() { r_auth "$level"; }
  set_auth() { ipmi lan set "$ch" auth "$(echo "$level" | tr '[:lower:]' '[:upper:]')" MD5; }
  ensure "authentication types at level $level" "MD5" r_auth_level set_auth
done
# ipmitool has no word for the OEM level, so this is the IPMI command "Set LAN
# Configuration Parameters", parameter 2: one byte for each of the five levels,
# and 0x04 is MD5. No account has the OEM level, so firmware that refuses this
# change is not a failure.
if [ -n "$(r_auth OEM)" ]; then
  r_auth_oem() { r_auth OEM; }
  set_auth_oem() { ipmi raw 0x0c 0x01 "$ch" 0x02 0x04 0x04 0x04 0x04 0x04; }
  soft=true
  ensure "authentication types at level OEM" "MD5" r_auth_oem set_auth_oem
  soft=false
fi

# IPMI 2.0 sessions: permit one suite only. For firmware that offers no suite
# above 14 that is suite 3 (SHA-1 with AES-128), the strongest that it has:
# its other suites have no encryption, a weaker integrity check or RC4. For
# firmware that offers suite 17 (SHA-256 with AES-128), see below.
# The privilege string has 15 letters: "a" permits a suite up to the
# administrator level, "X" does not permit it.
r_cipher_privs() { lanp | field "Cipher Suite Priv Max"; }
set_cipher_privs() { ipmi lan set "$ch" cipher_privs "$want_privs"; }
# one_letter <position>: 15 letters, "a" at the position (0 to 14), "X" at the others.
one_letter() {
  local i=0 s=""
  while [ $i -lt 15 ]; do
    if [ "$i" -eq "$1" ]; then s="${s}a"; else s="${s}X"; fi
    i=$((i + 1))
  done
  echo "$s"
}
offered=$(lanp | field "RMCP+ Cipher Suites" | tr ',' ' ')
cur_privs=$(r_cipher_privs)
if [ -z "$offered" ] || [ "${#cur_privs}" -ne 15 ]; then
  note "cipher suites: this firmware does not show a suite list and a 15-letter privilege string; not changed"
else
  above_14=false
  count=0
  pos17=""
  for s in $offered; do
    if [ "$s" -gt 14 ]; then above_14=true; fi
    if [ "$s" -eq 17 ]; then pos17=$count; fi
    count=$((count + 1))
  done
  pos=""
  case " $offered " in *" 3 "*) pos=3 ;; esac
  if $above_14; then
    # Firmware that offers a suite above 14 cannot use the 15 letters by suite
    # number. The IPMI specification does not decide the order of the letters,
    # and firmware differs. Supermicro X13 firmware, and X11 firmware that
    # offers suite 17, show one letter for each suite of the list, in the
    # order of the list, and "X" after them. The script goes on only if the
    # string shows that order: it has no letter after the list, and it has a
    # letter that permits a suite at a position whose number is not a suite of
    # the list. It then permits only suite 17, with the letter at the position
    # of suite 17 in the list.
    # Session tests from the network proved that order on X11 firmware
    # 1.74.19: after the change, suite 17 opened a session and suite 3 was
    # refused. X13 firmware has no such test.
    # If the firmware reads the letters by suite number after all, that letter
    # is for a suite that it does not offer: the change then permits no suite
    # at all, and it cannot permit a weak one. The script makes sure of that
    # before a change.
    want_privs=""
    if [ -n "$pos17" ] && [ "$pos17" -lt 15 ]; then want_privs=$(one_letter "$pos17"); fi
    list_form=$(printf '%s\n' "$cur_privs" | awk -v n="$count" -v list=" $offered " '{
      after = (n <= 15 && substr($0, n + 1) !~ /[^X]/)
      shown = 0
      for (i = 1; i <= n && i <= 15; i++)
        if (substr($0, i, 1) != "X" && index(list, " " (i - 1) " ") == 0) shown = 1
      print (after && shown) ? "yes" : "no" }')
    if [ -z "$want_privs" ]; then
      note "cipher suites: the firmware offers '$offered': a suite above 14, but suite 17 is not one of its first 15 suites; not changed"
    elif [ "$cur_privs" = "$want_privs" ]; then
      :
    elif case " $offered " in *" $pos17 "*) true ;; *) false ;; esac; then
      note "cipher suites: the firmware offers '$offered' and shows '$cur_privs'. Suite 17 is at position $pos17 of the list (the first position is 0), and the firmware also offers suite $pos17. If the letters are in the order of the suite numbers, a change permits suite $pos17; not changed."
    elif [ "$list_form" != yes ]; then
      note "cipher suites: the firmware offers '$offered' and shows '$cur_privs'. That does not show that the letters are in the order of the list, so the order of the letters is not known; not changed."
    else
      raw_privs=$(ipmi raw 0x0c 0x02 "$ch" 0x18 0x00 0x00 | tr -s ' \n' ' ' | sed 's/^ //; s/ $//')
      ensure "cipher suites (only suite 17 permitted; the firmware offers '$offered'; privilege bytes before: '$raw_privs')" "$want_privs" r_cipher_privs set_cipher_privs
    fi
  elif [ -z "$pos" ]; then
    note "cipher suites: the firmware offers '$offered', which does not have suite 3; not changed"
  else
    # The suite number is the position of the letter.
    want_privs=$(one_letter "$pos")
    ensure "cipher suites (only suite 3 permitted)" "$want_privs" r_cipher_privs set_cipher_privs
  fi
fi

# ------------------------------------------------------------ network access
r_access() {
  local i; i=$(ipmi channel info "$ch")
  echo "$i" | awk '/Volatile\(active\) Settings/ { s = "active" } /Non-Volatile Settings/ { s = "saved" }
    /Access Mode/ { v = $0; sub(/.*: */, "", v); sub(/[ \t]+$/, "", v); r = r s "=" v " " } END { sub(/ $/, "", r); print r }'
}
r_ipsrc()   { lanp | field "IP Address Source"; }
r_ipaddr()  { lanp | field "IP Address"; }
r_netmask() { lanp | field "Subnet Mask"; }
r_gateway() { lanp | field "Default Gateway IP"; }
set_ipsrc_static() { ipmi lan set "$ch" ipsrc static; }
set_ipaddr()  { ipmi lan set "$ch" ipaddr "$1"; }
set_netmask() { ipmi lan set "$ch" netmask "$1"; }
set_gateway() { ipmi lan set "$ch" defgw ipaddr "$1"; }

r_sol() {
  local s; s=$(ipmi sol info "$ch")
  echo "enabled=$(echo "$s" | field "Enabled") encryption=$(echo "$s" | field "Force Encryption") authentication=$(echo "$s" | field "Force Authentication") privilege=$(echo "$s" | field "Privilege Level")"
}
r_sol_enabled() { ipmi sol info "$ch" | field "Enabled"; }

if [ "$lan" = on ]; then
  ensure "address source" "Static Address" r_ipsrc set_ipsrc_static
  if [ -n "$address" ]; then
    ensure "address" "$address" r_ipaddr set_ipaddr "$address"
  elif [ "$(r_ipaddr)" = "0.0.0.0" ] || [ -z "$(r_ipaddr)" ]; then
    echo "FAILED address: LAN access is wanted, but the BMC has no address and none was given"
    failed=$((failed + 1))
  fi
  [ -n "$netmask" ] && ensure "netmask" "$netmask" r_netmask set_netmask "$netmask"
  [ -n "$gateway" ] && ensure "gateway" "$gateway" r_gateway set_gateway "$gateway"
  set_access_on() { ipmi lan set "$ch" access on; }
  ensure "IPMI sessions on the LAN" "active=always available saved=always available" r_access set_access_on
  # The privilege level is first: some firmware refuses the two "force"
  # settings while the level is lower than administrator.
  sol_want="enabled=true encryption=true authentication=true privilege=ADMINISTRATOR"
  set_sol_on() {
    ipmi sol set privilege-level admin "$ch"
    ipmi sol set force-encryption true "$ch"
    ipmi sol set force-authentication true "$ch"
    ipmi sol set enabled true "$ch"
    # Some firmware refuses the ipmitool form of these settings. Then use the
    # IPMI command "Set SOL Configuration Parameters": parameter 2 with 0xc4
    # (encryption, authentication, administrator level) and parameter 1 with
    # 0x01 (enabled).
    if [ "$(r_sol)" != "$sol_want" ]; then
      ipmi raw 0x0c 0x21 "$ch" 0x02 0xc4
      ipmi raw 0x0c 0x21 "$ch" 0x01 0x01
    fi
  }
  ensure "serial-over-LAN" "$sol_want" r_sol set_sol_on
else
  set_sol_off() { ipmi sol set enabled false "$ch"; }
  ensure "serial-over-LAN" "false" r_sol_enabled set_sol_off
  set_access_off() { ipmi lan set "$ch" access off; }
  ensure "IPMI sessions on the LAN" "active=disabled saved=disabled" r_access set_access_off
  # Static, so that a DHCP server cannot give the BMC an address.
  source_before=$(r_ipsrc)
  ensure "address source" "Static Address" r_ipsrc set_ipsrc_static
  # Some firmware keeps an old static address and shows it again minutes
  # after the change of the source. Write the empty address on top of it now,
  # although the BMC shows 0.0.0.0 at this time.
  if [ "$source_before" != "Static Address" ] && ! $check; then
    set_ipaddr 0.0.0.0 >/dev/null
    set_gateway 0.0.0.0 >/dev/null
  fi
  soft=true
  ensure "address" "0.0.0.0" r_ipaddr set_ipaddr 0.0.0.0
  ensure "gateway" "0.0.0.0" r_gateway set_gateway 0.0.0.0
  soft=false
fi

# -------------------------------------------------------- management LAN port
# Supermicro command: 00 = the dedicated port only, 01 = the first host port,
# 02 = the host port if the dedicated port has no link. The firmware of some
# boards answers with a different form; this script does not change those.
if [ "$lan_mode" = dedicated ]; then
  r_lan_mode() { ipmi raw 0x30 0x70 0x0c 0 | tr -d ' \n'; }
  set_lan_mode() { ipmi raw 0x30 0x70 0x0c 1 0; }
  case "$(r_lan_mode)" in
    00|01|02) ensure "management port (00 = dedicated only)" "00" r_lan_mode set_lan_mode ;;
    *) note "management port: this firmware does not use the Supermicro port command in the known form; not changed" ;;
  esac
fi

# --------------------------------------------------------------- power policy
if [ -n "$power_policy" ]; then
  r_policy() { ipmi chassis status | field "Power Restore Policy"; }
  set_policy() { ipmi chassis policy "$power_policy"; }
  ensure "power restore policy" "$power_policy" r_policy set_policy
fi

# ---------------------------------------------------------------------- clock
# The BMC clock is a count of seconds since 1970. Raw commands read and set
# it, because the text that ipmitool prints differs between versions.
#
# Firmware with a time zone setting gives its local time, not UTC. For that,
# the IPMI command "Get SEL Time UTC Offset" gives the minutes from UTC to the
# BMC time; 0x07ff means "not specified". Older firmware does not have the
# command. In those two cases the BMC time is UTC.
hex_bytes() {
  local n=$1 x; shift
  [ $# -eq "$n" ] || return 1
  for x in "$@"; do
    case "$x" in [0-9a-f][0-9a-f]) ;; *) return 1 ;; esac
  done
}
bmc_time() {
  local b
  b=$(ipmi raw 0x0a 0x48) || return 1
  # shellcheck disable=SC2086
  set -- $b
  hex_bytes 4 "$@" || return 1
  echo $(( 0x$4 << 24 | 0x$3 << 16 | 0x$2 << 8 | 0x$1 ))
}
# Prints the seconds from UTC to the BMC time; 0 if the BMC gives none.
utc_offset_answer=""
bmc_utc_offset() {
  local m
  # shellcheck disable=SC2086
  set -- $utc_offset_answer
  hex_bytes 2 "$@" || { echo 0; return; }
  m=$(( 0x$2 << 8 | 0x$1 ))
  if [ "$m" -eq 2047 ]; then echo 0; return; fi
  [ "$m" -ge 32768 ] && m=$(( m - 65536 ))
  if [ "$m" -lt -1440 ] || [ "$m" -gt 1440 ]; then echo 0; return; fi
  echo $(( m * 60 ))
}
# Prints the seconds between the BMC clock and the host clock. The BMC clock
# is correct if it agrees with the host as the IPMI specification tells (local
# time with the offset) or as plain UTC; the smaller difference counts.
clock_diff() {
  local t a b
  t=$(bmc_time) || { echo unknown; return; }
  a=$(( t - clock_offset - $(date +%s) )); a=${a#-}
  b=$(( t - $(date +%s) )); b=${b#-}
  if [ "$b" -lt "$a" ]; then echo "$b"; else echo "$a"; fi
}
# Supermicro firmware (seen on X10 and X11 boards) has an NTP mode. In that
# mode the BMC keeps its own time, with a time zone, and ignores the time
# that this script sets. If its NTP servers do not answer, its clock drifts.
#
# In the lab the BMC time is UTC, set from the host by this script, with NTP
# off. So when the clock is wrong and the BMC ignores the new time, a BMC in
# NTP mode gets: NTP off, time zone +0000, no daylight saving time.
#
# Supermicro does not publish these two requests. They are the ones that the
# Supermicro program SMCIPMITool sends for "ipmi oem x10cfg ntp". The read
# answer has one byte for NTP (01 = on), five ASCII characters for the time
# zone and one byte for daylight saving time; the write has the same seven
# bytes. Other firmware refuses the read, and then this script writes
# nothing. A real run changed the mode on an X10 and on an X11 board.
smc_mode_wanted="00 2b 30 30 30 30 00"
smc_mode_bytes() {
  local b
  b=$(ipmi raw 0x30 0x68 0x01 0x00 0x00) || return 1
  # shellcheck disable=SC2086
  set -- $b
  hex_bytes 7 "$@" || return 1
  echo "$*"
}
# Prints the meaning of the seven bytes; "not given" if they have no meaning.
smc_mode_text() {
  local zone
  # shellcheck disable=SC2086
  set -- $1
  hex_bytes 7 "$@" || { echo "not given"; return; }
  # shellcheck disable=SC2059
  zone=$(printf "\\x$2\\x$3\\x$4\\x$5\\x$6")
  case "$zone" in [+-][0-9][0-9][0-9][0-9]) ;; *) echo "not given"; return ;; esac
  echo "NTP $([ "$1" = 00 ] && echo off || echo on), time zone $zone, daylight saving time $([ "$7" = 00 ] && echo off || echo on)"
}
# True if the BMC gives a time mode that has a meaning and NTP is on.
smc_ntp_is_on() {
  [ "$(smc_mode_text "$1")" != "not given" ] && [ "${1%% *}" != 00 ]
}
clock_set_answer=""
set_clock() {
  local now=$(( $(date +%s) + clock_offset ))
  clock_set_answer=$(ipmi raw 0x0a 0x49 $(( now & 255 )) $(( now >> 8 & 255 )) $(( now >> 16 & 255 )) $(( now >> 24 & 255 )) | tr '\n' ' ')
}
utc_offset_answer=$(ipmi raw 0x0a 0x5c | tr '\n' ' ')
clock_offset=$(bmc_utc_offset)
d=$(clock_diff)
if [ "$d" = unknown ]; then
  note "clock: the BMC did not give its time; not changed"
elif [ "$d" -gt 60 ]; then
  if $check; then
    mode=$(smc_mode_bytes) || mode=""
    if smc_ntp_is_on "$mode"; then
      echo "WOULD CHANGE time mode (Supermicro): '$(smc_mode_text "$mode")' -> '$(smc_mode_text "$smc_mode_wanted")'"
      changed=$((changed + 1))
    fi
    echo "WOULD CHANGE clock: the BMC is $d seconds from the host clock"
    changed=$((changed + 1))
  else
    set_clock
    d2=$(clock_diff)
    if [ "$d2" = unknown ] || [ "$d2" -gt 60 ]; then
      # The BMC did not take the time. Look for the NTP mode.
      mode=$(smc_mode_bytes) || mode=""
      if smc_ntp_is_on "$mode"; then
        # shellcheck disable=SC2086
        out=$(ipmi raw 0x30 0x68 0x01 0x01 0x00 0x00 0x2b 0x30 0x30 0x30 0x30 0x00 | tr '\n' ' ')
        sleep 5
        mode2=$(smc_mode_bytes) || mode2=""
        if [ "$mode2" = "$smc_mode_wanted" ]; then
          echo "CHANGED time mode (Supermicro): '$(smc_mode_text "$mode")' (bytes $mode) -> '$(smc_mode_text "$mode2")'"
          changed=$((changed + 1))
          set_clock
          d2=$(clock_diff)
        else
          echo "FAILED time mode (Supermicro): wanted '$(smc_mode_text "$smc_mode_wanted")', the BMC shows '$(smc_mode_text "$mode2")' (bytes '$mode2'; before: bytes '$mode'). Answer of the BMC: '${out% }'"
          failed=$((failed + 1))
        fi
      fi
    fi
    if [ "$d2" != unknown ] && [ "$d2" -le 60 ]; then
      echo "CHANGED clock: the BMC was $d seconds from the host clock, now $d2"
      changed=$((changed + 1))
    else
      mode=$(smc_mode_bytes) || mode=""
      echo "FAILED clock: the BMC was $d seconds from the host clock and is now $d2. Answer of the BMC to the new time: '${clock_set_answer% }'. Its time zone offset: $(( clock_offset / 60 )) minutes (answer: '${utc_offset_answer% }'). Its time: '$(ipmi sel time get | tr '\n' ' ' | sed 's/ *$//')'. Supermicro time mode: $(smc_mode_text "$mode")."
      failed=$((failed + 1))
    fi
  fi
fi

echo "SUMMARY changed=$changed failed=$failed"
# 3: the script did all its work, but the BMC refused one or more settings.
[ "$failed" -eq 0 ] || exit 3
