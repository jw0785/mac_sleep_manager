#!/bin/bash

# need to know
# macos rely on EC.RTC for almost every maintenance task. there's only so much i can do.

# Configuration
IDLE_TIME_SEC=900            # idle_time
TIME_RESOLUTION=60           # time_resolution
TIME_RESOLUTION_SLEEP=5      # time_resolution during sleep
THRESHOLD_PERCENT=15         # threshold (battery drop % during sleep to trigger hibernate)
LOW_BATTERY_THRESHOLD=20     # low_battery_threshold
IDLE_DURATION_THRESHOLD=86400   # in seconds (trigger hibernate after sleep duration on BATTERY)
THRESHOLD_RESPONSE="hibernate" # threshold_response (hibernate or sleep)
PERMISSION="tty"             # permission {none, tty} - prevent sleep if active tty/ssh exists
is_tcp_keepalive=false
BOOT_DELAY_SEC=120           # min uptime before starting; lets boot / post-update first-run tasks settle
WAKE_SETTLE_SEC=20           # never force sleep this soon after a wake: lid/key wakes start as darkwake and get promoted ~1-2s later
USER_ACTIVE_SEC=15           # keyboard/trackpad input this recent means someone is at the machine
# darkwake, sched related
is_calaccessd_allowed=false         # necessary for calendar time to leave. unless you don't use icalendar.
                                    # TODO: disable for now, trigger rapid consecutive darkwake and cause states desync
is_analytics_allowed=false
is_handoff_allowed=false
## extra
is_lessbright_allowed=false
is_video_override=true              # override video players
LOG_FILE="/var/log/sleep_manager.log"
# Internal _State Variables
_STATE="awake"
_BATTERY_AT_SLEEP=100
_LAST_HANDLED_WAKE=0
_DECISION_WAKE=""            # wake id this tick decided on
_SLEEP_START_TIME=0
_CAFFEINATE_PID=""
_IS_GAUGE_DESYNC=false
_BATT=""                     # last reading, set by _batt_read
_PREV_BATT=""
_BATT_CURRENT_MA=0
_BATT_DATA_AGE=0
_SLEEP_CURRENT_LIMIT=1500
_AC_POWER=0                  # 1 on AC, refreshed every tick
_PREV_AC_POWER=-1
_BG_ASSERT_BIN="/tmp/.sleep_mgr_assert"
_PAGE_FAILURE_ALERTED_WAKE=""
_PAGE_FAILURE_PURGED_WAKE=""
_PAGE_FAILURES=""             # accumulated failure lines
_PAGE_FAILURE_CLEARED_TS=-1   # dmesg timestamp of the last failure purge fixed
_HAS_T2=false                # probed after the boot delay
_IDLE_HELD_BY=""             # display holders last logged as blocking idle sleep
_TTY_HELD_WAKE=""            # last wake the ssh skip was logged
# shared with the --pre-sleep hook process
_STATE_FILE="/var/run/sleep_manager.state"         # mirrors _STATE
_PRESLEEP_FILE="/var/run/sleep_manager.presleep"   # "<wake id> <epoch> <batt>", cleared on wake
_PW_BIN="/var/run/sleep_manager_powerwatch"
_SELF=""                     # script path for the hook

# ---------- utils ----------
_log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') - $1" >> "$LOG_FILE"
}
_set_state() {
    _STATE=$1
    echo "$1" > "$_STATE_FILE" 2>/dev/null
}
# launchd minimum environment, manual impl for timeout
_timeout() { local s=$1; shift; /usr/bin/perl -e 'alarm shift; exec @ARGV' "$s" "$@"; }
_caffeinate_start() {
    [[ -n "$_CAFFEINATE_PID" ]] && kill "$_CAFFEINATE_PID" 2>/dev/null
    caffeinate -s -w $$ &
    _CAFFEINATE_PID=$!
}
_caffeinate_stop() {
    [[ -n "$_CAFFEINATE_PID" ]] && kill "$_CAFFEINATE_PID" 2>/dev/null
    _CAFFEINATE_PID=""
}
# don't do wake-time math with kern.waketime vs `date`: on this machine the calendar comes back from sleep hours off
_wake_id() {
    sysctl -n kern.wake_abs_time 2>/dev/null
}
# seconds awake since the last wake (or since boot if it hasn't slept)
_awake_sec() {
    local now w
    now=$(sysctl -n kern.monotonicclock_usecs 2>/dev/null | awk '{print $2}')
    w=$(_wake_id)
    [[ -z "$now" ]] && { echo 999999; return; }
    echo $(( (now - ${w:-0}) / 1000000000 ))
}
_wake_info() {
    ioreg -n IOPMrootDomain -r -d1 2>/dev/null | awk -F'= ' '
        /"Wake Reason"/ {r=$2} /"System Capabilities"/ {c=$2}
        END {gsub(/"/,"",r); printf "reason=%s caps=%s", (r==""?"?":r), (c==""?"?":c)}'
}
_idle_sec() {
    echo $(( $(ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {print $NF; exit}') / 1000000000 ))
}
_batt_read() {
    # # TODO: FIX STALE VOLTAGE DURING DARKWAKE
    # _lerp_vsoc() {
    #     local mv=$(( $1 + 50 )) i
    #     local -a mV=(3300 3400 3600 3750 3850 3950 4100 4200)
    #     local -a soc=(0    3    10   30   50   70   90   100)
    #     if (( mv <= mV[0] )); then echo 0; return; fi
    #     if (( mv >= mV[${#mV[@]}-1] )); then echo 100; return; fi
    #     for (( i=1; i<${#mV[@]}; i++ )); do
    #         if (( mv <= mV[i] )); then
    #             echo $(( soc[i-1] + (mv - mV[i-1]) * (soc[i] - soc[i-1]) / (mV[i] - mV[i-1]) ))
    #             return
    #         fi
    #     done
    # }
    local raw
    raw=$(ioreg -r -n AppleSmartBattery)
    local pct
    pct=$(pmset -g batt | grep -oE '[0-9]+%' | head -1 | tr -d '%')
    if [[ -z "$pct" ]]; then
        _BATT=""
        return
    fi
    local ext_power amp
    ext_power=$(echo "$raw" | awk '/ExternalConnected/{print $NF; exit}')
    amp=$(echo "$raw" | awk '/"InstantAmperage"/{print $NF; exit}')
    [[ -n "$amp" ]] && _BATT_CURRENT_MA=$(( -amp ))
    if [[ "$ext_power" == "Yes" ]]; then
        _BATT=$pct
        _PREV_BATT=""
        return
    fi
    local update_time now
    update_time=$(echo "$raw" | awk '/^ *"UpdateTime"/{print $NF; exit}')
    now=$(date +%s)
    _BATT_DATA_AGE=$(( now - ${update_time:-0} ))
    if [[ "$_IS_GAUGE_DESYNC" == true ]]; then
        _BATT=$pct
        return
    fi
    if [[ "${1:-}" != "validate" ]]; then
        _BATT=$pct
        return
    fi
    if [[ -n "$_PREV_BATT" ]] && (( pct >= _PREV_BATT + 2 )); then
        _log "Gauge desync: ${pct}% > prev ${_PREV_BATT}% on DC (impossible). Locking to hibernate."
        _IS_GAUGE_DESYNC=true
        _BATT=$pct
        return
    fi
    _PREV_BATT=$pct
    _BATT=$pct
}
_is_on_ac() {
    pmset -g batt | grep -q "AC Power"
    return $?
}
_is_display_asleep() {
    if ! ioreg -n IODisplayWrangler | grep -i IOPowerManagement | grep -q 'CurrentPowerState"=4'; then
        return 0
    fi
    # apparently mpv can hold wrangler at 4 with lid closed — fall back to clamshell
    if pgrep -x "mpv" > /dev/null; then
        ioreg -c IOPMrootDomain | grep -q '"AppleClamshellState" = Yes'
        return $?
    fi
    return 1
}
# prevent sleep collision with full wake transition
_is_full_wake() {
    # T2 phantom USBC wake: EC routes USB-C bus noise through ACPI lid sensor for reasons,
    # powering on display even though lid is physically closed.
    # On battery, USBC can never be a real user wake (charger would switch to AC).
    if ! _is_on_ac; then
        if (( $(_awake_sec) < 120 )); then
            ioreg -c IOPMrootDomain | grep -q '"Wake Reason" = "EC.USBC"' && return 1
        fi
    fi
    if ! _is_display_asleep; then
        # address usb insertion phantom wake
        ioreg -c IOPMrootDomain | grep -q '"AppleClamshellState" = Yes' && ! _is_on_ac && return 1
        return 0
    fi
    # lid-open transition: woke recently(30 sec) from lid open, display not on yet
    if (( $(_awake_sec) < 30 )); then
        ioreg -c IOPMrootDomain | grep -q '"Wake Reason" = "EC.LidOpen"' && return 0
    fi
    return 1
}
_has_active_tty() {
    local ACTIVE_TTYS SSH_SESSIONS
    if [[ "$PERMISSION" == "tty" ]]; then
        # Only count SSH sessions, not local terminal windows
        ACTIVE_TTYS=$(who | grep -v "console" | grep -v "ttys" | wc -l)
        if [[ "$ACTIVE_TTYS" -gt 0 ]]; then
            return 0
        fi
        # Also check for active SSH processes directly
        if pgrep -x sshd > /dev/null 2>&1; then
            SSH_SESSIONS=$(ss -tnp 2>/dev/null | grep -c ":22" || netstat -an | grep "\.22 " | grep -c ESTABLISHED)
            if [[ "$SSH_SESSIONS" -gt 0 ]]; then
                return 0
            fi
        fi
    fi
    return 1
}
_media_pause() {
    _log "Pausing known media players..."
    # native pause
    osascript -e 'ignoring application responses' \
              -e 'tell application "System Events"' \
              -e '  if exists (processes where name is "VLC") then tell application "VLC" to stop' \
              -e '  if exists (processes where name is "Spotify") then tell application "Spotify" to pause' \
              -e 'end tell' \
              -e 'end ignoring' >/dev/null 2>&1

    if pgrep -x "mpv" > /dev/null; then
        rm -f /tmp/mpv_resume.*.playlist /tmp/mpv_resume.*.pos /tmp/mpv_resume.*.time /tmp/mpv_resume.*.bin
        (
            idx=0
            for sock in /tmp/mpvsocket.*; do
                [[ -S "$sock" ]] || continue
                raw_pl=$(echo '{"command":["get_property","playlist"]}' | nc -w 1 -U "$sock" 2>/dev/null)
                raw_pos=$(echo '{"command":["get_property","playlist-pos"]}' | nc -w 1 -U "$sock" 2>/dev/null)
                raw_time=$(echo '{"command":["get_property","time-pos"]}' | nc -w 1 -U "$sock" 2>/dev/null)
                echo "$raw_pl" | grep -o '"filename":"[^"]*"' | sed 's/"filename":"//;s/"$//' > "/tmp/mpv_resume.${idx}.playlist"
                echo "$raw_pos" | sed 's/.*"data":\([0-9]*\).*/\1/' > "/tmp/mpv_resume.${idx}.pos"
                echo "$raw_time" | sed 's/.*"data":\([0-9.]*\).*/\1/' > "/tmp/mpv_resume.${idx}.time"
                if [[ -s "/tmp/mpv_resume.${idx}.playlist" ]]; then
                    # relaunch the same binary depending on bin or application path
                    ps -o comm= -p "${sock##*.}" > "/tmp/mpv_resume.${idx}.bin" 2>/dev/null
                    _log "mpv: saved state from $sock (idx=$idx)."
                    echo '{"command":["quit"]}' | nc -w 1 -U "$sock" >/dev/null 2>&1
                    (( idx++ ))
                else
                    rm -f "/tmp/mpv_resume.${idx}.playlist" "/tmp/mpv_resume.${idx}.pos" "/tmp/mpv_resume.${idx}.time" "/tmp/mpv_resume.${idx}.bin"
                fi
            done
        ) &
        local save_pid=$!
        ( sleep 10; kill "$save_pid" 2>/dev/null ) &
        local wd_pid=$!
        wait "$save_pid" 2>/dev/null
        kill "$wd_pid" 2>/dev/null; wait "$wd_pid" 2>/dev/null
        if ls /tmp/mpv_resume.*.playlist >/dev/null 2>&1; then
            if pgrep -x "mpv" > /dev/null; then
                killall mpv 2>/dev/null
                _log "mpv: sent SIGTERM."
                sleep 1
                pgrep -x "mpv" > /dev/null && killall -9 mpv 2>/dev/null && _log "mpv: force-killed (SIGKILL)."
            fi
        else
            _log "mpv: no IPC sockets found. Sending SIGSTOP."
            killall -STOP mpv 2>/dev/null
        fi
    fi
}
# undo _media_pause
_media_resume() {
    if pgrep -x "mpv" > /dev/null; then
        killall -CONT mpv 2>/dev/null && _log "mpv: sent SIGCONT to surviving instances."
        rm -f /tmp/mpv_resume.*.playlist /tmp/mpv_resume.*.pos /tmp/mpv_resume.*.time /tmp/mpv_resume.*.bin
        _log "mpv: cleaned stale state files."
    else
        local console_uid console_user
        console_uid=$(stat -f %u /dev/console)
        console_user=$(stat -f %Su /dev/console)
        for pl_file in /tmp/mpv_resume.*.playlist; do
            [[ -f "$pl_file" ]] || continue
            local idx="${pl_file#/tmp/mpv_resume.}" && idx="${idx%.playlist}"
            [[ -f "/tmp/mpv_resume.${idx}.pos" ]] || continue
            local pos time_pos bin start_args=""
            bin=$(cat "/tmp/mpv_resume.${idx}.bin" 2>/dev/null)
            [[ -x "$bin" ]] || bin=/usr/local/bin/mpv
            pos=$(cat "/tmp/mpv_resume.${idx}.pos" 2>/dev/null)
            time_pos=$(cat "/tmp/mpv_resume.${idx}.time" 2>/dev/null)
            [[ -n "$pos" ]] && start_args="--playlist-start=$pos"
            [[ -n "$time_pos" && "$time_pos" != "0" && "$time_pos" != "0.000000" ]] && start_args="$start_args --start=$time_pos"
            (
                launchctl asuser "$console_uid" sudo -u "$console_user" "$bin" --playlist="$pl_file" $start_args >/dev/null 2>&1 &
                local mpv_pid=$!
                sleep 5
                if kill -0 "$mpv_pid" 2>/dev/null; then
                    _log "mpv: relaunched instance $idx with $bin (pos=$pos, time=$time_pos)."
                else
                    _log "mpv: instance $idx exited within 5s ($bin, pos=$pos)."
                fi
            ) &
            rm -f "/tmp/mpv_resume.${idx}.pos" "/tmp/mpv_resume.${idx}.time" "/tmp/mpv_resume.${idx}.bin"
        done
    fi
}
_smb_save() {
    rm -f /tmp/smb_resume.*
    local idx=0
    while read -r src; do
        echo "$src" > "/tmp/smb_resume.${idx}"
        (( idx++ ))
    done < <(_timeout 5 mount -t smbfs 2>/dev/null | awk '{print $1}')
    (( idx > 0 )) && _log "SMB: saved $idx active mount(s)."
}
_smb_restore() {
    local has_state=false
    for f in /tmp/smb_resume.*; do [[ -f "$f" ]] && has_state=true && break; done
    [[ "$has_state" == false ]] && return
    local console_uid console_user
    console_uid=$(stat -f %u /dev/console)
    console_user=$(stat -f %Su /dev/console)
    if [[ "$console_uid" == "0" || -z "$console_uid" ]]; then
        _log "SMB: no GUI user, skipping restore."
        rm -f /tmp/smb_resume.*
        return
    fi
    local mounted seen=" "
    mounted=$(_timeout 10 mount -t smbfs 2>/dev/null | awk '{print $1}' | sed 's#^//[^/]*@#//#')
    for f in /tmp/smb_resume.*; do
        [[ -f "$f" ]] || continue
        local src rest host share
        src=$(cat "$f" 2>/dev/null)
        [[ -z "$src" ]] && continue
        rest="${src#//}"; host="${rest%%/*}"; host="${host##*@}"; share="${rest#*/}"; share="${share%%/*}"
        # no user: mount table truncates the email account, so keychain misses and prompts
        local smb_url="smb://$host/$share"
        [[ "$seen" == *" $smb_url "* ]] && continue
        seen="$seen$smb_url "
        if grep -qxF "//$host/$share" <<< "$mounted"; then
            _log "SMB: $smb_url still mounted, skipping."
            continue
        fi
        _log "SMB: reconnecting $smb_url"
        local up=false
        for _ in $(seq 30); do nc -z -G 1 "$host" 445 2>/dev/null && up=true && break; sleep 1; done
        if [[ "$up" == false ]]; then
            _log "SMB: $host unreachable after 30s, skipping $smb_url"
            continue
        fi
        _timeout 60 launchctl asuser "$console_uid" sudo -u "$console_user" \
            osascript -e "mount volume \"$smb_url\"" >/dev/null 2>&1 \
            && _log "SMB: mounted $smb_url" || _log "SMB: failed to mount $smb_url"
    done
    rm -f /tmp/smb_resume.*
}
# pmset write makes powerd reload *all* Energy Saver prefs, write only diff to improve performance
_PM_CUR=""; _PM_LIVE=""; _PM_SRC=""; _PM_QA=""; _PM_QB=""; _PM_QC=""
# monitor macos live value change
_pm_read() {
    _PM_CUR=$(pmset -g custom 2>/dev/null)
    _PM_LIVE=$(pmset -g 2>/dev/null | sed -n '/^Currently in use:/,$p')
    _PM_SRC=Battery
    pmset -g batt 2>/dev/null | head -1 | grep -q "AC Power" && _PM_SRC=AC
}
_pm_want() {  # <-a|-b|-c> <key> <value>
    local scope=$1 key=$2 val=$3 p cur found=false need=false profiles="Battery AC"
    [[ "$scope" == "-b" ]] && profiles="Battery"
    [[ "$scope" == "-c" ]] && profiles="AC"
    for p in $profiles; do
        # ignore profiles that doesn't list the key, e.g. lessbright on AC
        cur=$(awk -v p="$p Power:" -v k="$key" '$0==p{f=1;next} /Power:$/{f=0} f&&$1==k{print $2;exit}' <<<"$_PM_CUR")
        [[ -z "$cur" ]] && continue
        found=true
        [[ "$cur" != "$val" ]] && need=true
    done
    # live value
    if [[ " $profiles " == *" $_PM_SRC "* ]]; then
        cur=$(awk -v k="$key" '$1==k{print $2;exit}' <<<"$_PM_LIVE")
        if [[ -n "$cur" ]]; then
            found=true
            [[ "$cur" != "$val" ]] && need=true
        fi
    fi
    # recover value
    [[ "$found" == false ]] && need=true
    [[ "$need" == true ]] || return
    case "$scope" in
        -b) _PM_QB+=" $key $val" ;;
        -c) _PM_QC+=" $key $val" ;;
        *)  _PM_QA+=" $key $val" ;;
    esac
}
_pm_apply() {
    local s q out
    for s in a b c; do
        case $s in a) q=$_PM_QA ;; b) q=$_PM_QB ;; c) q=$_PM_QC ;; esac
        [[ -z "$q" ]] && continue
        # word splitting of $q is intended
        if out=$(sudo pmset -$s $q 2>&1); then
            _log "pmset -$s$q"
        else
            _log "pmset -$s$q failed: $out"
        fi
    done
    _PM_QA=""; _PM_QB=""; _PM_QC=""
}
_pm_enforce() {
    _pm_read
    _pm_want -a hibernatemode 3
    _pm_want -a proximitywake 0
    # macOS doesn't re-evaluate standby on source change, so we have to enforce it manually
    if _is_on_ac; then
        _pm_want -a standby 0
    else
        _pm_want -a standby 1
        _pm_want -a highstandbythreshold 20 # default 50%
        _pm_want -a standbydelaylow 300 # default 10800 min
        _pm_want -a standbydelayhigh 86400 # default 86400 min
    fi
    # gpuswitch doesn't take effect on intel mac with dgpu in realtime, and risk corrupt memory due to driver activity
    _pm_want -a powernap 0
    _pm_want -a womp 0
    if [[ "$is_tcp_keepalive" == false ]]; then
        _pm_want -a tcpkeepalive 0
        _pm_want -a networkoversleep 0
    fi
    if [[ "$is_lessbright_allowed" == false ]]; then
        _pm_want -a lessbright 0
    fi
    _pm_apply
}
# after hibernation the kernel can fail to page in part of the sealed OS
# seen: dyld shared cache in the OS cryptex -> apfs_pagein EBADMSG -> CODE SIGNING invalid page
# every new ObjC process that touches those pages fail in dyld, loginwindow and menu based restart included,
_page_failure_lines() {
    # error 94 / Bad message = EBADMSG, the sealed-volume hash check failing
    dmesg 2>/dev/null | grep -E \
        -e 'CODE SIGNING: .*rejecting invalid page .* in file "(/System/|/usr/(lib|libexec|bin|sbin)/)' \
        -e 'decmpfs_pagein_compressed: .*Verification failed' \
        -e 'apfs_pagein[a-z_]*:[0-9]+: .*(error 94|Bad message)' \
        | grep -v '"/System/Volumes/Data/'
}
# dmesg is a 128 KB ring and rolls over in under a minute here, a 60s poll misses failures
_page_collect_failures() {
    local new
    new=$(_page_failure_lines | awk -v c="$_PAGE_FAILURE_CLEARED_TS" '{t=$0; sub(/^\[ */,"",t); if (t+0 > c+0) print}')
    [[ -z "$new" ]] && return
    _PAGE_FAILURES=$(printf '%s\n%s\n' "$_PAGE_FAILURES" "$new" | grep . | awk '!seen[$0]++' | tail -200)
}
# TODO: improve granularity?
# sleep, but look at dmesg every 15s; "wake": return early on a new wake
_sleep_watching() {
    local left=$1 until=${2:-} step w0=""
    [[ "$until" == "wake" ]] && w0=$(_wake_id)
    while (( left > 0 )); do
        step=$(( left < 15 ? left : 15 ))
        sleep "$step"
        left=$(( left - step ))
        _page_collect_failures
        if [[ -n "$w0" && "$(_wake_id)" != "$w0" ]]; then return; fi
    done
}
# 16 KB at a page-aligned offset, dd fails if the kernel still rejects the chunk
_page_read_chunk() {
    [[ -n "$2" ]] && dd if="$1" of=/dev/null bs=4096 skip=$(( $2 / 4096 )) count=4 2>/dev/null
}
# test prior failure, 0: all clear, 1: still failing, 2: nothing to reread
_page_probe_failed() {
    local kind f1 rest ino off f m n=0
    while read -r kind f1 rest; do
        case "$kind" in
            cs) _page_read_chunk "$rest" "$(( f1 ))" || return 1 ;;
            ap)
                ino=${rest% *}; off=${rest#* }
                if [[ "$f1" == os.dmgs* ]]; then
                    # the OS cryptex's kernel inode numbers don't match what the graft shows, try the offset in each shared cache file instead
                    m=0
                    for f in /System/Volumes/Preboot/Cryptexes/OS/System/Library/dyld/dyld_shared_cache_*; do
                        (( $(stat -f %z "$f" 2>/dev/null || echo 0) > off )) || continue
                        _page_read_chunk "$f" "$off" || return 1
                        m=$((m + 1))
                    done
                    (( m > 0 )) || return 1
                else
                    # sealed system volume, opened by inode through volfs
                    _page_read_chunk "/.vol/$(stat -f %d /)/$ino" "$off" || return 1
                fi ;;
        esac
        n=$((n + 1))
    done < <(sed -nE \
        -e 's/.*rejecting invalid page .* from offset (0x[0-9a-f]+) in file "(\/(System|usr\/(lib|libexec|bin|sbin))\/[^"]*)".*/cs \1 \2/p' \
        -e 's/.*apfs_pagein:[0-9]+: ([^ ]+) ino ([0-9]+)\/.* f_offset ([0-9]+) .*error 94.*/ap \1 \2 \3/p' <<<"$_PAGE_FAILURES" | sort -u)
    (( n > 0 )) || return 2
}
_warn_user_reboot() {
    local console_uid console_user dir t
    console_uid=$(stat -f %u /dev/console)
    console_user=$(stat -f %Su /dev/console)
    if [[ "$console_uid" == "0" || -z "$console_uid" ]]; then
        _log "No GUI user logged in; cannot show reboot warning."
        return
    fi
    # open/Terminal are ObjC and can be killed by the same fault, so also write to the user's open ttys
    for t in /dev/ttys[0-9]*; do
        [[ -c "$t" && "$(stat -f %Su "$t")" == "$console_user" ]] || continue
        printf '\r\n\033[1;31m[sleep_manager] macOS is failing to load system code. New apps will crash until reboot. Save your work, then run: sudo shutdown -r now\033[0m\r\n' 2>/dev/null > "$t" &
    done
    dir=$(mktemp -d /tmp/sleep_manager_alert.XXXXXX) || return
    cat > "$dir/warning.command" <<'EOF'
#!/bin/bash
printf '\033[1;31m%s\033[0m\n\n' 'sleep_manager: macOS needs a restart'
cat <<'MSG'
macOS can no longer read part of its own system
code correctly. Apps you open from now on will likely crash at launch
(browsers, System Settings), and Restart in the Apple menu may do nothing.
Apps that are already open mostly keep running, but can crash too.

Save your work in open apps, then restart. See /var/log/sleep_manager.log
MSG
printf '\nPress Enter to restart now (sudo shutdown -r now), or close this window: '
read -r _ && { sudo shutdown -r now || echo 'Restart failed. Hold the power button for 10 seconds.'; }
EOF
    chown -R "$console_user" "$dir"
    chmod 755 "$dir/warning.command"
    (
        launchctl asuser "$console_uid" sudo -u "$console_user" open -a Terminal "$dir/warning.command" 2>/dev/null
        rc=$?
        if (( rc == 0 )); then
            _log "Opened Terminal reboot warning."
        else
            _log "WARNING: failed to open Terminal reboot warning (exit $rc)."
        fi
    ) &
}
# the deamon breaks update. no idea how. it just does. have to abort it on update detected
_os_update_signal() {
    local s
    s=$(pgrep -lf 'UpdateBrainService|startosinstall|osinstallersetupd' 2>/dev/null | head -1)
    [[ -z "$s" ]] && s=$(pmset -g assertions 2>/dev/null \
        | grep -oE 'com\.apple\.(MAAutoClient\.softwareupdated\.msu\.(PrepareUpdate|ApplyUpdate)|SoftwareUpdate\.PostLogout)' | head -1)
    echo "$s"
}
# unload for current session only
_exit_if_os_updating() {
    local s
    s=$(_os_update_signal)
    [[ -z "$s" ]] && return 0
    _log "macOS update in progress ($s). Unloading until next boot."
    _pm_enforce   # undo hibernate-prep pmset if we were mid hibernate_now
    launchctl bootout system/local.me.sleep_manager 2>/dev/null
    exit 0
}
# prevent dangling sleep
_sleep_gate() {
    local why=$1 cur age idle
    cur=$(_wake_id)
    if [[ -n "$_DECISION_WAKE" && "$cur" != "$_DECISION_WAKE" ]]; then
        _log "Not sleeping ($why): system slept and woke again since this was decided."
        return 1
    fi
    age=$(_awake_sec)
    if (( age < WAKE_SETTLE_SEC )); then
        _log "Not sleeping ($why): woke ${age}s ago, still settling ($(_wake_info))."
        return 1
    fi
    idle=$(_idle_sec)
    if (( idle < USER_ACTIVE_SEC )); then
        _log "Not sleeping ($why): keyboard/trackpad input ${idle}s ago."
        return 1
    fi
    _exit_if_os_updating
    return 0
}
# returns 1 while the system is in the broken state; warns once per wake
_check_system_integrity() {
    local hit wake rc
    _page_collect_failures
    [[ -z "$_PAGE_FAILURES" ]] && return 0
    hit=$(tail -1 <<<"$_PAGE_FAILURES")
    wake=$(_wake_id)
    [[ "$wake" == "$_PAGE_FAILURE_ALERTED_WAKE" ]] && return 1
    _log "CRITICAL: kernel failing to page in system code: $hit"
    # once per wake purge if page corrupted
    if [[ "$wake" != "$_PAGE_FAILURE_PURGED_WAKE" ]]; then
        _PAGE_FAILURE_PURGED_WAKE=$wake
        purge 2>/dev/null
        _page_collect_failures
        _page_probe_failed; rc=$?
        if (( rc == 0 )); then
            _PAGE_FAILURE_CLEARED_TS=$(tail -1 <<<"$_PAGE_FAILURES" | sed -E 's/^\[ *([0-9.]+).*/\1/')
            _PAGE_FAILURES=""
            _log "Failing chunks read clean after purge. Holding off on the reboot warning."
            return 0
        fi
        (( rc == 1 )) && _log "Purge didn't help, a failing chunk still fails." \
            || _log "Purge done, but no failing chunk could be identified to re-read."
    fi
    _PAGE_FAILURE_ALERTED_WAKE=$wake
    _warn_user_reboot
    return 1
}
_disable_powernap() {
    local src="/System/Library/FeatureFlags/Domain/powerd.plist"
    local dst="/Library/FeatureFlags/Domain/powerd.plist"
    if [[ ! -f "$src" ]]; then
        _log "powerd feature flag plist not found, skipping."
        return 1
    fi
    sudo mkdir -p /Library/FeatureFlags/Domain
    sudo cp "$src" "$dst"
    local keys
    keys=$(/usr/libexec/PlistBuddy -c "Print" "$dst" 2>/dev/null \
        | grep "= Dict" | sed 's/ *\(.*\) = Dict.*/\1/')
    for key in $keys; do
        local val
        val=$(/usr/libexec/PlistBuddy -c "Print :${key}:Enabled" "$dst" 2>/dev/null)
        if [[ "$val" == "true" ]]; then
            sudo /usr/libexec/PlistBuddy -c "Set :${key}:Enabled false" "$dst"
            _log "Disabled feature flag: $key"
        fi
    done
}
# T2 only: BackgroundTask assertion to hold darkwake
_build_bg_assert() {
    rm -f "$_BG_ASSERT_BIN"
    if [[ "$_HAS_T2" == true ]] && ! [[ -x "$_BG_ASSERT_BIN" ]]; then
        cc -framework IOKit -framework CoreFoundation -O2 -o "$_BG_ASSERT_BIN" -x c - <<'ASSERT_SRC'
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <signal.h>
#include <stdlib.h>
#include <unistd.h>
static IOPMAssertionID aid;
void cleanup(int s) { if (aid) IOPMAssertionRelease(aid); _exit(0); }
int main(int argc, char **argv) {
    signal(SIGTERM, cleanup);
    signal(SIGINT, cleanup);
    if (IOPMAssertionCreateWithName(CFSTR("BackgroundTask"),
            kIOPMAssertionLevelOn, CFSTR("sleep_manager"), &aid))
        return 1;
    sleep(argc > 1 ? atoi(argv[1]) : 65);
    IOPMAssertionRelease(aid);
}
ASSERT_SRC
        [[ -x "$_BG_ASSERT_BIN" ]] && _log "Compiled BackgroundTask helper." \
            || _log "WARNING: failed to compile BackgroundTask helper."
    fi
}
# stop darkwake schedulers and cancel their pending wakes
_disable_wake_schedulers() {
    local console_uid dt line
    if [[ "$is_calaccessd_allowed" == false ]]; then
        _log "Disabling calaccessd to prevent calendar events from scheduling darkwake"
        console_uid=$(stat -f %u /dev/console)
        if [[ "$console_uid" == "0" || -z "$console_uid" ]]; then
            _log "No GUI user logged in; skipping calaccessd toggle."
        else
            launchctl disable "gui/${console_uid}/com.apple.calaccessd"
            sudo killall calaccessd 2>/dev/null && _log "Stopped calaccessd."
        fi
        # purge orphaned wake alarms left in powerd's schedule
        pmset -g sched 2>/dev/null | grep "calaccessd" | while read -r line; do
            dt=$(echo "$line" | sed "s/.*wake at \(.*\) by.*/\1/")
            sudo pmset schedule cancel wake "$dt" 2>/dev/null && _log "Cancelled orphaned calaccessd wake alarm."
        done
    fi
    if [[ "$is_analytics_allowed" == false ]]; then
        _log "Disabling osanalytics to prevent analytics wake scheduling."
        sudo launchctl disable system/com.apple.osanalytics.osanalyticshelper
        sudo killall osanalyticshelper 2>/dev/null && _log "Stopped osanalyticshelper."
        console_uid=$(stat -f %u /dev/console)
        if [[ "$console_uid" != "0" && -n "$console_uid" ]]; then
            launchctl disable "gui/${console_uid}/com.apple.osanalytics.user.cachedelete"
        fi
        pmset -g sched 2>/dev/null | grep "osanalytics" | while read -r line; do
            dt=$(echo "$line" | sed "s/.*wake at \(.*\) by.*/\1/")
            sudo pmset schedule cancel wake "$dt" 2>/dev/null && _log "Cancelled orphaned osanalytics wake alarm."
        done
    fi
    # use Al Dente, don't let OBC schedule and drain battery during sleep
    _log "Disabling Optimized Battery Charging maintenance wakes."
    sudo defaults write com.apple.smartcharging isEnabled -bool false 2>/dev/null
    sudo killall PowerUIAgent 2>/dev/null && _log "Stopped PowerUIAgent."
    pmset -g sched 2>/dev/null | grep "com.apple.obc" | while read -r line; do
        dt=$(echo "$line" | sed "s/.*wake at \(.*\) by.*/\1/")
        sudo pmset schedule cancel wake "$dt" 2>/dev/null && _log "Cancelled orphaned OBC wake alarm."
    done
    if [[ "$is_handoff_allowed" == false ]]; then
        _log "Disabling Handoff to prevent handoff wake scheduling."
        sudo defaults write /Library/Preferences/com.apple.coreservices.useractivityd.plist ActivityAdvertisingAllowed -bool false
        sudo defaults write /Library/Preferences/com.apple.coreservices.useractivityd.plist ActivityReceivingAllowed -bool false
        sudo killall useractivityd 2>/dev/null && _log "Stopped useractivityd."
    fi
}

# utils
# video override
hibernate_now() {
    local why=${1:-}
    _log "Initiating hibernate..."
    if [[ "$why" != idle ]] && _is_full_wake; then
        _log "Full wake in progress, aborting hibernate."
        return 1
    fi
    _sleep_gate "hibernate" || return 1
    handle_presleep hibernate
    sleep 5
    if { [[ "$why" != idle ]] && _is_full_wake; } || ! _sleep_gate "hibernate"; then
        _log "Hibernate called off after prep. Restoring defaults."
        _pm_enforce
        # media/SMB saved and caffeinate dropped until next real wake
        _set_state sleeping
        return 1
    fi
    sudo pmset sleepnow
    _set_state hibernating
}
sleep_now() {
    local why=${1:-}
    if [[ "$_STATE" == "awake" ]]; then
        _SLEEP_START_TIME=$(date +%s)
    fi
    if [[ "$_IS_GAUGE_DESYNC" == true ]] && ! _is_on_ac; then
        _log "Gauge desync active. Routing to hibernate instead of sleep."
        hibernate_now "$why"
        return $?
    fi
    _log "Initiating sleep..."
    if [[ "$why" != idle ]] && _is_full_wake; then
        _log "Full wake in progress, aborting sleep."
        return 1
    fi
    _sleep_gate "sleep" || return 1
    handle_presleep
    # _media_pause can take 10s+
    if ! _sleep_gate "sleep"; then
        _set_state sleeping
        return 1
    fi
    local ts_before=$(date +%s)
    sudo pmset sleepnow
    _set_state sleeping
    sleep $TIME_RESOLUTION
    local elapsed=$(( $(date +%s) - ts_before ))
    if (( elapsed < TIME_RESOLUTION + 30 )); then
        _log "WARNING: Sleep not honored (returned in ${elapsed}s)."
    fi
}

# main handlers
# prep before any sleep: ours, or macOS's via the hook
handle_presleep() {
    local mode=${1:-sleep}
    # full wake only: resaving from darkwake clobbers the smb list
    if [[ "$_STATE" == "awake" ]]; then
        # marker first so a concurrent hook skips
        echo "$(_wake_id) $(date +%s) $_BATT" > "$_PRESLEEP_FILE" 2>/dev/null
        _smb_save
        _media_pause
    fi
    _caffeinate_stop
    if [[ "$mode" == "hibernate" ]]; then
        _pm_read
        _pm_want -a standbydelaylow 0
        _pm_want -a standbydelayhigh 0
        _pm_want -a hibernatemode 25
        _pm_want -b networkoversleep 0
        _pm_want -b powernap 0
        _pm_want -b womp 0
        _pm_apply
    else
        _pm_enforce
    fi
}
handle_wake() {
    local is_new_wake=false
    # != vs >: mach time of a wake is unique per boot, the calendar version can go backwards
    if [[ -n "$_DECISION_WAKE" && "$_DECISION_WAKE" != "$_LAST_HANDLED_WAKE" ]]; then
        is_new_wake=true
        _LAST_HANDLED_WAKE=$_DECISION_WAKE
    fi
    if [[ "$_STATE" == "awake" && "$is_new_wake" == false ]]; then
        # bad pages only fail when first read, which can be after handle_wake pass
        _check_system_integrity
        return
    fi
    _log "System woke up ($(_wake_info))."
    local was_hibernating=false
    [[ "$_STATE" == "hibernating" ]] && was_hibernating=true
    _set_state awake
    # the next sleep needs its own pre-sleep
    rm -f "$_PRESLEEP_FILE"
    if [[ "$_IS_GAUGE_DESYNC" == true ]]; then
        _log "User wake: clearing gauge desync flag."
        _IS_GAUGE_DESYNC=false
        _PREV_BATT=""
    fi
    _caffeinate_start
    _pm_enforce
    # prevent ObjC process crash loop in events of vm corruption
    if ! _check_system_integrity; then
        _log "Skipping SMB/mpv/coreaudiod restore until reboot."
        return
    fi
    # blocking in case media player use file before mount
    _smb_restore
    _media_resume
    if [[ "$was_hibernating" == true ]]; then
        sudo killall coreaudiod 2>/dev/null && _log "Restarted coreaudiod (post-hibernate)."
    fi
}
# display off: darkwake, or awake with panel off
handle_darkwake() {
    _batt_read validate
    [[ -z "$_BATT" ]] && return
    _adopt_os_sleep

    # On battery with stale data: hold darkwake open until battery driver refreshes
    if [[ "$_AC_POWER" -eq 0 ]] && (( _BATT_DATA_AGE > 60 )); then
        _log "Battery data stale (${_BATT_DATA_AGE}s old). Holding darkwake for fresh reading."
        local assert_pid got_fresh=false i
        if [[ "$_HAS_T2" == true ]] && [[ -x "$_BG_ASSERT_BIN" ]]; then
            "$_BG_ASSERT_BIN" 65 &
        else
            caffeinate -s -t 65 &
        fi
        assert_pid=$!
        for (( i=0; i<12; i++ )); do
            sleep 5
            if _is_full_wake; then break; fi
            _batt_read validate
            if (( _BATT_DATA_AGE <= 60 )); then
                got_fresh=true
                break
            fi
        done
        kill "$assert_pid" 2>/dev/null; wait "$assert_pid" 2>/dev/null
        if [[ "$got_fresh" == false ]] && ! _is_full_wake; then
            _log "No fresh battery data after 60s darkwake hold. Forcing hibernation."
            hibernate_now
            return
        fi
    fi

    # Absolute low battery check happens only when display is off
    if [[ "$_AC_POWER" -eq 0 && "$_BATT" -le "$LOW_BATTERY_THRESHOLD" ]]; then
        _log "Low battery threshold met while display off ($_BATT%). Response: $THRESHOLD_RESPONSE"
        _BATTERY_AT_SLEEP=$_BATT
        if [[ "$THRESHOLD_RESPONSE" == "hibernate" ]]; then
            hibernate_now
        else
            sleep_now
        fi
        return
    fi

    if [[ "$_STATE" == "sleeping" ]]; then
        _darkwake_resleep
    elif [[ "$_STATE" == "awake" ]]; then
        handle_display_off
    fi
}
# taking over darkwake after a subscribed macOS sleep
_adopt_os_sleep() {
    local wake ts batt
    [[ "$_STATE" == "awake" ]] || return 1
    read -r wake ts batt 2>/dev/null < "$_PRESLEEP_FILE" || return 1
    [[ "$wake" == "$_LAST_HANDLED_WAKE" ]] || return 1
    _log "Darkwake after a sleep macOS started (pre-sleep ran at ${batt:-?}%). Taking it over."
    _caffeinate_stop
    _BATTERY_AT_SLEEP=${batt:-$_BATT}
    _SLEEP_START_TIME=${ts:-$(date +%s)}
    _set_state sleeping
}
_darkwake_resleep() {
    local drop
    sleep 3
    _batt_read
    drop=$(( _BATTERY_AT_SLEEP - _BATT ))
    if [[ "$drop" -ge "$THRESHOLD_PERCENT" ]]; then
        _log "Battery dropped by $drop%. Hibernating."
        sleep 30 # wait for VM settle
        if ! _is_full_wake; then
            if [[ "$THRESHOLD_RESPONSE" == "hibernate" ]]; then
                hibernate_now
            else
                sleep_now
            fi
        else
            _log "Aborted re-sleep, display is on (user woke system)."
        fi
    elif [[ "$_AC_POWER" -eq 0 ]] && (( $(date +%s) - _SLEEP_START_TIME >= IDLE_DURATION_THRESHOLD )); then
        _log "Asleep for $(( $(date +%s) - _SLEEP_START_TIME ))s on battery, exceeds ${IDLE_DURATION_THRESHOLD}s threshold. Hibernating."
        hibernate_now
    elif [[ "$_AC_POWER" -eq 0 ]] && (( _BATT_CURRENT_MA > _SLEEP_CURRENT_LIMIT )); then
        _log "Abnormal current during sleep: ${_BATT_CURRENT_MA}mA (limit ${_SLEEP_CURRENT_LIMIT}mA). Forcing hibernation."
        hibernate_now
    else
        # Not enough drain yet, but re-sleep in case of phantom wake like t2 macbook touchbar
        _log "Darkwake detected ($(_wake_info)). Re-applying pmset and waiting 30s to settle."
        _pm_enforce
        sleep 30
        if _is_full_wake; then
            _log "Aborted re-sleep, display is on (user woke system)."
        elif _sleep_gate "darkwake re-sleep"; then
            sudo pmset sleepnow
        fi
    fi
}
handle_display_off() {
    if _has_active_tty; then
        # TTY is actively running, skip forcing manual sleep
        # low battery is handled above
        if [[ "$_TTY_HELD_WAKE" != "$_DECISION_WAKE" ]]; then
            _log "Display off and awake, but an SSH session is open. Not forcing sleep. Battery: $_BATT%."
            _TTY_HELD_WAKE=$_DECISION_WAKE
        fi
        return
    fi
    _log "Display off and awake with no TTY. Battery: $_BATT%. Forcing sleep."
    _BATTERY_AT_SLEEP=$_BATT
    sleep_now
}
# lid open idle sleep
handle_idle() {
    local idle holders
    if _has_active_tty; then
        idle=$(_idle_sec)
        _log "Active TTY detected, skipping sleep. IDLE=$idle"
        return
    fi
    idle=$(_idle_sec)
    # _log "Light path: IDLE=$idle wrangler=$(ioreg -n IODisplayWrangler | grep -o 'CurrentPowerState"=[0-9]*')"
    if [[ "$idle" -gt "$IDLE_TIME_SEC" ]]; then
        _batt_read
        # log assertion holders
        holders=$(pmset -g assertions 2>/dev/null | sed -nE 's/^ *pid [0-9]+\(([^)]+)\).*(NoDisplaySleepAssertion|PreventUserIdleDisplaySleep) named: "([^"]*)".*/\1:\3/p' | sort -u | paste -sd, -)
        if [[ -n "$holders" && "$is_video_override" == false ]]; then
            [[ "$holders" != "$_IDLE_HELD_BY" ]] && _log "Idle for $idle seconds, but $holders keeps the display on. Not sleeping (is_video_override=false)."
            _IDLE_HELD_BY=$holders
            return
        fi
        _IDLE_HELD_BY=""
        _log "Idle for $idle seconds${holders:+ (display held on by $holders)}. Recording battery at $_BATT% and sleeping."
        _BATTERY_AT_SLEEP=$_BATT
        sleep_now idle
    else
        _IDLE_HELD_BY=""
    fi
}

# main
# init
_init_once() {
    local boot_sec up_sec
    if [[ -f "$LOG_FILE" ]] && (( $(stat -f %z "$LOG_FILE" 2>/dev/null || echo 0) > 5242880 )); then
        cp "$LOG_FILE" "$LOG_FILE.1" && : > "$LOG_FILE"
    fi
    # measure boot duration for better uptime estimation
    boot_sec=$(sysctl -n kern.boottime 2>/dev/null | sed 's/{ sec = \([0-9]*\).*/\1/')
    up_sec=$(( $(date +%s) - ${boot_sec:-0} ))
    if (( up_sec < BOOT_DELAY_SEC )); then
        _log "Booted ${up_sec}s ago; delaying start by $(( BOOT_DELAY_SEC - up_sec ))s."
        _sleep_watching $(( BOOT_DELAY_SEC - up_sec ))
    fi
    # init rewrites pmset / feature flags
    _exit_if_os_updating
    _log "Starting Sleep Manager..."
    _HAS_T2=$(system_profiler SPiBridgeDataType 2>/dev/null | grep -q "T2" && echo true || echo false)
    _caffeinate_start
    _disable_powernap
    _pm_enforce
    _log "Applied pmset settings."
    [[ -n "$(dmesg 2>/dev/null | head -1)" ]] || _log "WARNING: dmesg unreadable; system integrity check is disabled."
    _build_bg_assert
    _disable_wake_schedulers
    _set_state awake
    # stale marker from a previous run
    rm -f "$_PRESLEEP_FILE"
    _start_powerwatch
}
_start_powerwatch() {
    pkill -f "^$_PW_BIN " 2>/dev/null   # remove stale daemon process
    rm -f "$_PW_BIN"
    cc -framework IOKit -framework CoreFoundation -O2 -o "$_PW_BIN" -x c - <<'POWERWATCH_SRC'
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <IOKit/IOMessage.h>
#include <signal.h>
#include <stdlib.h>
#include <sys/wait.h>
#include <unistd.h>
static io_connect_t root;
static char **hook;
static pid_t parent;
// macOS waits up to 30 s for an answer, give the hook 25
static void run_hook(void) {
    pid_t pid = fork();
    if (pid < 0) return;
    if (pid == 0) { setpgid(0, 0); execv(hook[0], hook); _exit(127); }
    for (int i = 0; i < 250; i++) {
        if (waitpid(pid, NULL, WNOHANG) == pid) return;
        usleep(100000);
    }
    kill(-pid, SIGKILL);
    waitpid(pid, NULL, 0);
}
static void on_power(void *ref, io_service_t svc, natural_t msg, void *arg) {
    switch (msg) {
    case kIOMessageCanSystemSleep:  // idle sleep asks first: never veto
        IOAllowPowerChange(root, (long)arg);
        break;
    case kIOMessageSystemWillSleep: // every sleep: lid, Apple menu, idle, pmset sleepnow
        run_hook();
        IOAllowPowerChange(root, (long)arg);
        break;
    }
}
// daemon gone: exit
static void check_parent(CFRunLoopTimerRef t, void *info) {
    if (getppid() != parent) exit(0);
}
int main(int argc, char **argv) {
    IONotificationPortRef port;
    io_object_t notifier;
    if (argc < 2) return 2;
    hook = argv + 1;
    parent = getppid();
    root = IORegisterForSystemPower(NULL, &port, on_power, &notifier);
    if (!root) return 1;
    CFRunLoopAddSource(CFRunLoopGetCurrent(), IONotificationPortGetRunLoopSource(port), kCFRunLoopCommonModes);
    CFRunLoopAddTimer(CFRunLoopGetCurrent(),
        CFRunLoopTimerCreate(NULL, CFAbsoluteTimeGetCurrent() + 5, 5, 0, 0, check_parent, NULL),
        kCFRunLoopCommonModes);
    CFRunLoopRun();
    return 0;
}
POWERWATCH_SRC
    if [[ ! -x "$_PW_BIN" ]]; then
        _log "WARNING: failed to compile powerwatch helper. Lid, Apple menu and idle sleeps skip pre-sleep."
        return 1
    fi
    "$_PW_BIN" /bin/bash "$_SELF" --pre-sleep &
    _log "Started powerwatch helper (pid $!): pre-sleep runs before every sleep."
}
# subscribe to os inited sleep
_presleep_hook() {
    local state start=$SECONDS
    [[ -f "$_PRESLEEP_FILE" ]] && return
    read -r state 2>/dev/null < "$_STATE_FILE"
    [[ "$state" == "awake" ]] || return
    _log "macOS is going to sleep on its own (lid, Apple menu or idle sleep). Running pre-sleep."
    _batt_read
    handle_presleep
    _log "Pre-sleep done in $(( SECONDS - start ))s."
}
_wait_tick() {
    if [[ "$_STATE" == "sleeping" || "$_STATE" == "hibernating" ]]; then
        sleep $TIME_RESOLUTION_SLEEP
    else
        _sleep_watching $TIME_RESOLUTION wake
    fi
}
_check_power_source() {
    _AC_POWER=0
    _is_on_ac && _AC_POWER=1
    if [[ "$_AC_POWER" -ne "$_PREV_AC_POWER" && "$_PREV_AC_POWER" -ne -1 ]]; then
        _log "Power source changed (AC=$_AC_POWER). Re-applying pmset."
        _pm_enforce
        if [[ "$_IS_GAUGE_DESYNC" == true ]]; then
            _log "Power source transition: clearing gauge desync flag."
            _IS_GAUGE_DESYNC=false
        fi
        _PREV_BATT=""
    fi
    _PREV_AC_POWER=$_AC_POWER
}
main() {
    _SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
    if [[ "${1:-}" == "--pre-sleep" ]]; then
        _presleep_hook
        return
    fi
    _init_once
    while true; do
        _wait_tick
        _exit_if_os_updating
        _DECISION_WAKE=$(_wake_id)
        _check_power_source
        if ! _is_full_wake; then
            handle_darkwake
            continue
        elif _is_full_wake; then
            handle_wake
        fi
        handle_idle
    done
}
# don't start when sourced
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
