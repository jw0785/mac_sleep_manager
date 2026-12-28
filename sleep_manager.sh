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
# Internal _State Variables
_STATE="awake"
_is_new_wake=false
_BATTERY_AT_SLEEP=100
_LAST_HANDLED_WAKE=0
_SLEEP_START_TIME=0
_CAFFEINATE_PID=""
_IS_GAUGE_DESYNC=false
_PREV_BATT=""
_BATT_CURRENT_MA=0
_BATT_DATA_AGE=0
_SLEEP_CURRENT_LIMIT=1500
_BG_ASSERT_BIN="/tmp/.sleep_mgr_assert"
_PAGE_FAILURE_ALERTED_WAKE=""
_PAGE_FAILURE_PURGED_WAKE=""
_PAGE_FAILURES=""             # accumulated failure lines
_PAGE_FAILURE_CLEARED_TS=-1   # dmesg timestamp of the last failure purge fixed
_HAS_T2=false                # probed after the boot delay
_IDLE_HELD_BY=""             # display holders last logged as blocking idle sleep

start_caffeinate() {
    [[ -n "$_CAFFEINATE_PID" ]] && kill "$_CAFFEINATE_PID" 2>/dev/null
    caffeinate -s -w $$ &
    _CAFFEINATE_PID=$!
}
stop_caffeinate() {
    [[ -n "$_CAFFEINATE_PID" ]] && kill "$_CAFFEINATE_PID" 2>/dev/null
    _CAFFEINATE_PID=""
}

# not /tmp: that's wiped at boot, and a panic reboot is exactly when the lead-up is needed
LOG_FILE="/var/log/sleep_manager.log"
log_msg() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') - $1" >> "$LOG_FILE"
}
# don't do wake-time math with kern.waketime vs `date`: on this machine the calendar comes back from sleep
# hours off (Dec 25: not advanced at the 05:41 wake, then 4h15m ahead at the 06:21 one) until timed fixes it.
# mach absolute time doesn't care: kern.wake_abs_time is the mach time of the last wake (0 = none since boot),
# field 2 of kern.monotonicclock_usecs is mach time now, both ns on Intel.
# changes on every wake from sleep (dark or full); a darkwake->fullwake promotion keeps it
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
get_idle_time() {
    echo $(( $(ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {print $NF; exit}') / 1000000000 ))
}
get_battery_level() {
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
        BATT=""
        return
    fi
    local ext_power amp
    ext_power=$(echo "$raw" | awk '/ExternalConnected/{print $NF; exit}')
    amp=$(echo "$raw" | awk '/"InstantAmperage"/{print $NF; exit}')
    [[ -n "$amp" ]] && _BATT_CURRENT_MA=$(( -amp ))
    if [[ "$ext_power" == "Yes" ]]; then
        BATT=$pct
        _PREV_BATT=""
        return
    fi
    local update_time now
    update_time=$(echo "$raw" | awk '/^ *"UpdateTime"/{print $NF; exit}')
    now=$(date +%s)
    _BATT_DATA_AGE=$(( now - ${update_time:-0} ))
    if [[ "$_IS_GAUGE_DESYNC" == true ]]; then
        BATT=$pct
        return
    fi
    if [[ "${1:-}" != "validate" ]]; then
        BATT=$pct
        return
    fi
    if [[ -n "$_PREV_BATT" ]] && (( pct >= _PREV_BATT + 2 )); then
        log_msg "Gauge desync: ${pct}% > prev ${_PREV_BATT}% on DC (impossible). Locking to hibernate."
        _IS_GAUGE_DESYNC=true
        BATT=$pct
        return
    fi
    _PREV_BATT=$pct
    BATT=$pct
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
is_full_wake() {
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
has_active_tty() {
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
pause_media() {
    log_msg "Pausing known media players..."
    # native pause
    osascript -e 'ignoring application responses' \
              -e 'tell application "System Events"' \
              -e '  if exists (processes where name is "VLC") then tell application "VLC" to stop' \
              -e '  if exists (processes where name is "Spotify") then tell application "Spotify" to pause' \
              -e 'end tell' \
              -e 'end ignoring' >/dev/null 2>&1

    if pgrep -x "mpv" > /dev/null; then
        rm -f /tmp/mpv_resume.*.playlist /tmp/mpv_resume.*.pos /tmp/mpv_resume.*.time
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
                    log_msg "mpv: saved state from $sock (idx=$idx)."
                    echo '{"command":["quit"]}' | nc -w 1 -U "$sock" >/dev/null 2>&1
                    (( idx++ ))
                else
                    rm -f "/tmp/mpv_resume.${idx}.playlist" "/tmp/mpv_resume.${idx}.pos" "/tmp/mpv_resume.${idx}.time"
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
                log_msg "mpv: sent SIGTERM."
                sleep 1
                pgrep -x "mpv" > /dev/null && killall -9 mpv 2>/dev/null && log_msg "mpv: force-killed (SIGKILL)."
            fi
        else
            log_msg "mpv: no IPC sockets found. Sending SIGSTOP."
            killall -STOP mpv 2>/dev/null
        fi
    fi
}
disable_powernap() {
    local src="/System/Library/FeatureFlags/Domain/powerd.plist"
    local dst="/Library/FeatureFlags/Domain/powerd.plist"
    if [[ ! -f "$src" ]]; then
        log_msg "powerd feature flag plist not found, skipping."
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
            log_msg "Disabled feature flag: $key"
        fi
    done
}
# launchd minimum environment need manual impl for timeout
_timeout() { local s=$1; shift; /usr/bin/perl -e 'alarm shift; exec @ARGV' "$s" "$@"; }
save_smb_mounts() {
    rm -f /tmp/smb_resume.*
    local idx=0
    while read -r src; do
        echo "$src" > "/tmp/smb_resume.${idx}"
        (( idx++ ))
    done < <(_timeout 5 mount -t smbfs 2>/dev/null | awk '{print $1}')
    (( idx > 0 )) && log_msg "SMB: saved $idx active mount(s)."
}
restore_smb_mounts() {
    local has_state=false
    for f in /tmp/smb_resume.*; do [[ -f "$f" ]] && has_state=true && break; done
    [[ "$has_state" == false ]] && return
    local console_uid console_user
    console_uid=$(stat -f %u /dev/console)
    console_user=$(stat -f %Su /dev/console)
    if [[ "$console_uid" == "0" || -z "$console_uid" ]]; then
        log_msg "SMB: no GUI user, skipping restore."
        rm -f /tmp/smb_resume.*
        return
    fi
    for f in /tmp/smb_resume.*; do
        [[ -f "$f" ]] || continue
        local src
        src=$(cat "$f" 2>/dev/null)
        [[ -z "$src" ]] && continue
        if _timeout 10 mount -t smbfs 2>/dev/null | grep -qF "$src"; then
            log_msg "SMB: $src still mounted, skipping."
            continue
        fi
        local smb_url="smb://${src#//}"
        launchctl asuser "$console_uid" sudo -u "$console_user" \
            open "$smb_url" 2>/dev/null && \
            log_msg "SMB: reconnecting $smb_url" || \
            log_msg "SMB: failed to open $smb_url"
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
            log_msg "pmset -$s$q"
        else
            log_msg "pmset -$s$q failed: $out"
        fi
    done
    _PM_QA=""; _PM_QB=""; _PM_QC=""
}
enforce_pmset() {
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
# doesn't need a sleep: Dec 25 it hit 2 min after a cold boot. disk copy was fine, only the cached page was bad
_page_failure_lines() {
    # error 94 / Bad message = EBADMSG, the sealed-volume hash check failing
    dmesg 2>/dev/null | grep -E \
        -e 'CODE SIGNING: .*rejecting invalid page .* in file "(/System/|/usr/(lib|libexec|bin|sbin)/)' \
        -e 'decmpfs_pagein_compressed: .*Verification failed' \
        -e 'apfs_pagein[a-z_]*:[0-9]+: .*(error 94|Bad message)' \
        | grep -v '"/System/Volumes/Data/'
}
# dmesg is a 128 KB ring and rolls over in under a minute here, a 60s poll misses failures
_collect_page_failures() {
    local new
    new=$(_page_failure_lines | awk -v c="$_PAGE_FAILURE_CLEARED_TS" '{t=$0; sub(/^\[ */,"",t); if (t+0 > c+0) print}')
    [[ -z "$new" ]] && return
    _PAGE_FAILURES=$(printf '%s\n%s\n' "$_PAGE_FAILURES" "$new" | grep . | awk '!seen[$0]++' | tail -200)
}
# TODO: improve granularity?
# sleep, but look at dmesg every 15s
_sleep_watching() {
    local left=$1 step
    while (( left > 0 )); do
        step=$(( left < 15 ? left : 15 ))
        sleep "$step"
        left=$(( left - step ))
        _collect_page_failures
    done
}
# 16 KB at a page-aligned offset, dd fails if the kernel still rejects the chunk
_read_chunk() {
    [[ -n "$2" ]] && dd if="$1" of=/dev/null bs=4096 skip=$(( $2 / 4096 )) count=4 2>/dev/null
}
# test prior failure, 0: all clear, 1: still failing, 2: nothing to reread
probe_failed_pages() {
    local kind f1 rest ino off f m n=0
    while read -r kind f1 rest; do
        case "$kind" in
            cs) _read_chunk "$rest" "$(( f1 ))" || return 1 ;;
            ap)
                ino=${rest% *}; off=${rest#* }
                if [[ "$f1" == os.dmgs* ]]; then
                    # the OS cryptex's kernel inode numbers don't match what the graft shows, try the offset in each shared cache file instead
                    m=0
                    for f in /System/Volumes/Preboot/Cryptexes/OS/System/Library/dyld/dyld_shared_cache_*; do
                        (( $(stat -f %z "$f" 2>/dev/null || echo 0) > off )) || continue
                        _read_chunk "$f" "$off" || return 1
                        m=$((m + 1))
                    done
                    (( m > 0 )) || return 1
                else
                    # sealed system volume, opened by inode through volfs
                    _read_chunk "/.vol/$(stat -f %d /)/$ino" "$off" || return 1
                fi ;;
        esac
        n=$((n + 1))
    done < <(sed -nE \
        -e 's/.*rejecting invalid page .* from offset (0x[0-9a-f]+) in file "(\/(System|usr\/(lib|libexec|bin|sbin))\/[^"]*)".*/cs \1 \2/p' \
        -e 's/.*apfs_pagein:[0-9]+: ([^ ]+) ino ([0-9]+)\/.* f_offset ([0-9]+) .*error 94.*/ap \1 \2 \3/p' <<<"$_PAGE_FAILURES" | sort -u)
    (( n > 0 )) || return 2
}
warn_user_reboot() {
    local console_uid console_user dir t
    console_uid=$(stat -f %u /dev/console)
    console_user=$(stat -f %Su /dev/console)
    if [[ "$console_uid" == "0" || -z "$console_uid" ]]; then
        log_msg "No GUI user logged in; cannot show reboot warning."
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
            log_msg "Opened Terminal reboot warning."
        else
            log_msg "WARNING: failed to open Terminal reboot warning (exit $rc)."
        fi
    ) &
}
# the deamon breaks update. no idea how. it just does. have to abort it on update detected
os_update_signal() {
    local s
    s=$(pgrep -lf 'UpdateBrainService|startosinstall|osinstallersetupd' 2>/dev/null | head -1)
    [[ -z "$s" ]] && s=$(pmset -g assertions 2>/dev/null \
        | grep -oE 'com\.apple\.(MAAutoClient\.softwareupdated\.msu\.(PrepareUpdate|ApplyUpdate)|SoftwareUpdate\.PostLogout)' | head -1)
    echo "$s"
}
# unload for current session only
exit_if_os_updating() {
    local s
    s=$(os_update_signal)
    [[ -z "$s" ]] && return 0
    log_msg "macOS update in progress ($s). Unloading until next boot."
    enforce_pmset   # undo hibernate-prep pmset if we were mid hibernate_now
    launchctl bootout system/local.me.sleep_manager 2>/dev/null
    exit 0
}
_DECISION_WAKE=""
# prevent dangling sleep
_sleep_gate() {
    local why=$1 cur age idle
    cur=$(_wake_id)
    if [[ -n "$_DECISION_WAKE" && "$cur" != "$_DECISION_WAKE" ]]; then
        log_msg "Not sleeping ($why): system slept and woke again since this was decided."
        return 1
    fi
    age=$(_awake_sec)
    if (( age < WAKE_SETTLE_SEC )); then
        log_msg "Not sleeping ($why): woke ${age}s ago, still settling ($(_wake_info))."
        return 1
    fi
    idle=$(get_idle_time)
    if (( idle < USER_ACTIVE_SEC )); then
        log_msg "Not sleeping ($why): keyboard/trackpad input ${idle}s ago."
        return 1
    fi
    exit_if_os_updating
    return 0
}
# returns 1 while the system is in the broken state; warns once per wake
check_system_integrity() {
    local hit wake rc
    _collect_page_failures
    [[ -z "$_PAGE_FAILURES" ]] && return 0
    hit=$(tail -1 <<<"$_PAGE_FAILURES")
    wake=$(_wake_id)
    [[ "$wake" == "$_PAGE_FAILURE_ALERTED_WAKE" ]] && return 1
    log_msg "CRITICAL: kernel failing to page in system code: $hit"
    # once per wake purge if page corrupted
    if [[ "$wake" != "$_PAGE_FAILURE_PURGED_WAKE" ]]; then
        _PAGE_FAILURE_PURGED_WAKE=$wake
        purge 2>/dev/null
        _collect_page_failures
        probe_failed_pages; rc=$?
        if (( rc == 0 )); then
            _PAGE_FAILURE_CLEARED_TS=$(tail -1 <<<"$_PAGE_FAILURES" | sed -E 's/^\[ *([0-9.]+).*/\1/')
            _PAGE_FAILURES=""
            log_msg "Failing chunks read clean after purge. Holding off on the reboot warning."
            return 0
        fi
        (( rc == 1 )) && log_msg "Purge didn't help, a failing chunk still fails." \
            || log_msg "Purge done, but no failing chunk could be identified to re-read."
    fi
    _PAGE_FAILURE_ALERTED_WAKE=$wake
    warn_user_reboot
    return 1
}
handle_wake() {
    log_msg "System woke up ($(_wake_info))."
    local was_hibernating=false
    [[ "$_STATE" == "hibernating" ]] && was_hibernating=true
    _STATE="awake"
    if [[ "$_IS_GAUGE_DESYNC" == true ]]; then
        log_msg "User wake: clearing gauge desync flag."
        _IS_GAUGE_DESYNC=false
        _PREV_BATT=""
    fi
    start_caffeinate
    enforce_pmset
    # prevent ObjC process crash loop in events of vm corruption
    if ! check_system_integrity; then
        log_msg "Skipping SMB/mpv/coreaudiod restore until reboot."
        return
    fi
    restore_smb_mounts
    if pgrep -x "mpv" > /dev/null; then
        killall -CONT mpv 2>/dev/null && log_msg "mpv: sent SIGCONT to surviving instances."
        rm -f /tmp/mpv_resume.*.playlist /tmp/mpv_resume.*.pos /tmp/mpv_resume.*.time
        log_msg "mpv: cleaned stale state files."
    else
        local console_uid console_user
        console_uid=$(stat -f %u /dev/console)
        console_user=$(stat -f %Su /dev/console)
        for pl_file in /tmp/mpv_resume.*.playlist; do
            [[ -f "$pl_file" ]] || continue
            local idx="${pl_file#/tmp/mpv_resume.}" && idx="${idx%.playlist}"
            [[ -f "/tmp/mpv_resume.${idx}.pos" ]] || continue
            local pos time_pos start_args=""
            pos=$(cat "/tmp/mpv_resume.${idx}.pos" 2>/dev/null)
            time_pos=$(cat "/tmp/mpv_resume.${idx}.time" 2>/dev/null)
            [[ -n "$pos" ]] && start_args="--playlist-start=$pos"
            [[ -n "$time_pos" && "$time_pos" != "0" && "$time_pos" != "0.000000" ]] && start_args="$start_args --start=$time_pos"
            launchctl asuser "$console_uid" sudo -u "$console_user" /usr/local/bin/mpv --playlist="$pl_file" $start_args >/dev/null 2>&1 &
            log_msg "mpv: relaunched instance $idx (pos=$pos, time=$time_pos)."
            rm -f "/tmp/mpv_resume.${idx}.pos" "/tmp/mpv_resume.${idx}.time"
        done
    fi
    if [[ "$was_hibernating" == true ]]; then
        sudo killall coreaudiod 2>/dev/null && log_msg "Restarted coreaudiod (post-hibernate)."
    fi
}
# video override
hibernate_now() {
    local why=${1:-}
    log_msg "Initiating hibernate..."
    if [[ "$why" != idle ]] && is_full_wake; then
        log_msg "Full wake in progress, aborting hibernate."
        return 1
    fi
    _sleep_gate "hibernate" || return 1
    save_smb_mounts
    pause_media
    stop_caffeinate
    _pm_read
    _pm_want -a standbydelaylow 0
    _pm_want -a standbydelayhigh 0
    _pm_want -a hibernatemode 25
    _pm_want -b networkoversleep 0
    _pm_want -b powernap 0
    _pm_want -b womp 0
    _pm_apply
    sleep 5
    if { [[ "$why" != idle ]] && is_full_wake; } || ! _sleep_gate "hibernate"; then
        log_msg "Hibernate called off after prep. Restoring defaults."
        enforce_pmset
        # media/SMB saved and caffeinate dropped until next real wake
        _STATE="sleeping"
        return 1
    fi
    sudo pmset sleepnow
    _STATE="hibernating"
}
sleep_now() {
    local why=${1:-}
    if [[ "$_STATE" == "awake" ]]; then
        _SLEEP_START_TIME=$(date +%s)
    fi
    if [[ "$_IS_GAUGE_DESYNC" == true ]] && ! _is_on_ac; then
        log_msg "Gauge desync active. Routing to hibernate instead of sleep."
        hibernate_now "$why"
        return $?
    fi
    log_msg "Initiating sleep..."
    if [[ "$why" != idle ]] && is_full_wake; then
        log_msg "Full wake in progress, aborting sleep."
        return 1
    fi
    _sleep_gate "sleep" || return 1
    save_smb_mounts
    pause_media
    enforce_pmset
    stop_caffeinate
    # pause_media can take 10s+
    if ! _sleep_gate "sleep"; then
        _STATE="sleeping"
        return 1
    fi
    local ts_before=$(date +%s)
    sudo pmset sleepnow
    _STATE="sleeping"
    sleep $TIME_RESOLUTION
    local elapsed=$(( $(date +%s) - ts_before ))
    if (( elapsed < TIME_RESOLUTION + 30 )); then
        log_msg "WARNING: Sleep not honored (returned in ${elapsed}s)."
    fi
}
if [[ -f "$LOG_FILE" ]] && (( $(stat -f %z "$LOG_FILE" 2>/dev/null || echo 0) > 5242880 )); then
    cp "$LOG_FILE" "$LOG_FILE.1" && : > "$LOG_FILE"
fi
# measure boot duration for better uptime estimation
_boot_sec=$(sysctl -n kern.boottime 2>/dev/null | sed 's/{ sec = \([0-9]*\).*/\1/')
_uptime=$(( $(date +%s) - ${_boot_sec:-0} ))
if (( _uptime < BOOT_DELAY_SEC )); then
    log_msg "Booted ${_uptime}s ago; delaying start by $(( BOOT_DELAY_SEC - _uptime ))s."
    _sleep_watching $(( BOOT_DELAY_SEC - _uptime ))
fi
# the one-time init below kills daemons and rewrites pmset/feature flags; don't do that mid-update
exit_if_os_updating
log_msg "Starting Sleep Manager..."
_HAS_T2=$(system_profiler SPiBridgeDataType 2>/dev/null | grep -q "T2" && echo true || echo false)
start_caffeinate
disable_powernap
enforce_pmset
log_msg "Applied pmset settings."
[[ -n "$(dmesg 2>/dev/null | head -1)" ]] || log_msg "WARNING: dmesg unreadable; system integrity check is disabled."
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
    [[ -x "$_BG_ASSERT_BIN" ]] && log_msg "Compiled BackgroundTask helper." \
        || log_msg "WARNING: failed to compile BackgroundTask helper."
fi
# one-time init that only needs to run at daemon start
if [[ "$is_calaccessd_allowed" == false ]]; then
    log_msg "Disabling calaccessd to prevent calendar events from scheduling darkwake"
    console_uid=$(stat -f %u /dev/console)
    if [[ "$console_uid" == "0" || -z "$console_uid" ]]; then
        log_msg "No GUI user logged in; skipping calaccessd toggle."
    else
        launchctl disable "gui/${console_uid}/com.apple.calaccessd"
        sudo killall calaccessd 2>/dev/null && log_msg "Stopped calaccessd."
    fi
    # purge orphaned wake alarms left in powerd's schedule
    pmset -g sched 2>/dev/null | grep "calaccessd" | while read -r line; do
        dt=$(echo "$line" | sed "s/.*wake at \(.*\) by.*/\1/")
        sudo pmset schedule cancel wake "$dt" 2>/dev/null && log_msg "Cancelled orphaned calaccessd wake alarm."
    done
fi
if [[ "$is_analytics_allowed" == false ]]; then
    log_msg "Disabling osanalytics to prevent analytics wake scheduling."
    sudo launchctl disable system/com.apple.osanalytics.osanalyticshelper
    sudo killall osanalyticshelper 2>/dev/null && log_msg "Stopped osanalyticshelper."
    console_uid=$(stat -f %u /dev/console)
    if [[ "$console_uid" != "0" && -n "$console_uid" ]]; then
        launchctl disable "gui/${console_uid}/com.apple.osanalytics.user.cachedelete"
    fi
    pmset -g sched 2>/dev/null | grep "osanalytics" | while read -r line; do
        dt=$(echo "$line" | sed "s/.*wake at \(.*\) by.*/\1/")
        sudo pmset schedule cancel wake "$dt" 2>/dev/null && log_msg "Cancelled orphaned osanalytics wake alarm."
    done
fi
# use Al Dente, don't let OBC schedule and drain battery during sleep
log_msg "Disabling Optimized Battery Charging maintenance wakes."
sudo defaults write com.apple.smartcharging isEnabled -bool false 2>/dev/null
sudo killall PowerUIAgent 2>/dev/null && log_msg "Stopped PowerUIAgent."
pmset -g sched 2>/dev/null | grep "com.apple.obc" | while read -r line; do
    dt=$(echo "$line" | sed "s/.*wake at \(.*\) by.*/\1/")
    sudo pmset schedule cancel wake "$dt" 2>/dev/null && log_msg "Cancelled orphaned OBC wake alarm."
done
if [[ "$is_handoff_allowed" == false ]]; then
    log_msg "Disabling Handoff to prevent handoff wake scheduling."
    sudo defaults write /Library/Preferences/com.apple.coreservices.useractivityd.plist ActivityAdvertisingAllowed -bool false
    sudo defaults write /Library/Preferences/com.apple.coreservices.useractivityd.plist ActivityReceivingAllowed -bool false
    sudo killall useractivityd 2>/dev/null && log_msg "Stopped useractivityd."
fi
PREV_AC_POWER=-1
while true; do
    if [[ "$_STATE" == "sleeping" || "$_STATE" == "hibernating" ]]; then
        sleep $TIME_RESOLUTION_SLEEP
    else
        _sleep_watching $TIME_RESOLUTION
    fi
    exit_if_os_updating
    _DECISION_WAKE=$(_wake_id)

    AC_POWER=0
    _is_on_ac && AC_POWER=1

    if [[ "$AC_POWER" -ne "$PREV_AC_POWER" && "$PREV_AC_POWER" -ne -1 ]]; then
        log_msg "Power source changed (AC=$AC_POWER). Re-applying pmset."
        enforce_pmset
        if [[ "$_IS_GAUGE_DESYNC" == true ]]; then
            log_msg "Power source transition: clearing gauge desync flag."
            _IS_GAUGE_DESYNC=false
        fi
        _PREV_BATT=""
    fi
    PREV_AC_POWER=$AC_POWER
    
    # Check if system just woke up or is in darkwake
    if ! is_full_wake; then
        # Dark: sleeping or darkwake (no graphics, no user, panel off).
        get_battery_level validate
        if [[ -z "$BATT" ]]; then continue; fi

        # On battery with stale data: hold darkwake open until battery driver refreshes
        if [[ "$AC_POWER" -eq 0 ]] && (( _BATT_DATA_AGE > 60 )); then
            log_msg "Battery data stale (${_BATT_DATA_AGE}s old). Holding darkwake for fresh reading."
            DW_ASSERT_PID=""
            if [[ "$_HAS_T2" == true ]] && [[ -x "$_BG_ASSERT_BIN" ]]; then
                "$_BG_ASSERT_BIN" 65 &
            else
                caffeinate -s -t 65 &
            fi
            DW_ASSERT_PID=$!
            DW_GOT_FRESH=false
            for (( dw_i=0; dw_i<12; dw_i++ )); do
                sleep 5
                if is_full_wake; then break; fi
                get_battery_level validate
                if (( _BATT_DATA_AGE <= 60 )); then
                    DW_GOT_FRESH=true
                    break
                fi
            done
            kill "$DW_ASSERT_PID" 2>/dev/null; wait "$DW_ASSERT_PID" 2>/dev/null
            if [[ "$DW_GOT_FRESH" == false ]] && ! is_full_wake; then
                log_msg "No fresh battery data after 60s darkwake hold. Forcing hibernation."
                hibernate_now
                continue
            fi
        fi

        # Absolute low battery check happens only when display is off
        if [[ "$AC_POWER" -eq 0 && "$BATT" -le "$LOW_BATTERY_THRESHOLD" ]]; then
            log_msg "Low battery threshold met while display off ($BATT%). Response: $THRESHOLD_RESPONSE"
            _BATTERY_AT_SLEEP=$BATT
            if [[ "$THRESHOLD_RESPONSE" == "hibernate" ]]; then
                hibernate_now
            else
                sleep_now
            fi
            continue
        fi

        # Check against battery drain threshold for hibernation transition:
        if [[ "$_STATE" == "sleeping" ]]; then
            sleep 3
            get_battery_level
            BATT_DROP=$(( _BATTERY_AT_SLEEP - BATT ))
            if [[ "$BATT_DROP" -ge "$THRESHOLD_PERCENT" ]]; then
                log_msg "Battery dropped by $BATT_DROP%. Hibernating."
                sleep 30 # wait for VM settle
               	if ! is_full_wake; then
	                if [[ "$THRESHOLD_RESPONSE" == "hibernate" ]]; then
	                    hibernate_now
	                else
	                    sleep_now
	                fi
                else
                	log_msg "Aborted re-sleep, display is on (user woke system)."
               	fi
            elif [[ "$AC_POWER" -eq 0 ]] && (( $(date +%s) - _SLEEP_START_TIME >= IDLE_DURATION_THRESHOLD )); then
                log_msg "Asleep for $(( $(date +%s) - _SLEEP_START_TIME ))s on battery, exceeds ${IDLE_DURATION_THRESHOLD}s threshold. Hibernating."
                hibernate_now
            elif [[ "$AC_POWER" -eq 0 ]] && (( _BATT_CURRENT_MA > _SLEEP_CURRENT_LIMIT )); then
                log_msg "Abnormal current during sleep: ${_BATT_CURRENT_MA}mA (limit ${_SLEEP_CURRENT_LIMIT}mA). Forcing hibernation."
                hibernate_now
            else
                # Not enough drain yet, but re-sleep in case of phantom wake like t2 macbook touchbar
                # handle darkwake here
                log_msg "Darkwake detected ($(_wake_info)). Re-applying pmset and waiting 30s to settle."
                enforce_pmset
                sleep 30
                if is_full_wake; then
                    log_msg "Aborted re-sleep, display is on (user woke system)."
                elif _sleep_gate "darkwake re-sleep"; then
                    sudo pmset sleepnow
                fi
            fi
        elif [[ "$_STATE" == "awake" ]]; then
           # Display off but we never initiated sleep — lid was closed
           # or system entered darkwake on its own. Force sleep.
           if has_active_tty; then
               # TTY is actively running, skip forcing manual sleep
               # (low battery is already handled above)
               :
           else
               log_msg "Display off and awake with no TTY. Battery: $BATT%. Forcing sleep."
               _BATTERY_AT_SLEEP=$BATT
               sleep_now
           fi
        fi
        continue
    elif is_full_wake; then
        # Display is on, update _state to awake
        _is_new_wake=false
        # != vs >: mach time of a wake is unique per boot, the calendar version can go backwards
        if [[ -n "$_DECISION_WAKE" && "$_DECISION_WAKE" != "$_LAST_HANDLED_WAKE" ]]; then
            _is_new_wake=true
            _LAST_HANDLED_WAKE=$_DECISION_WAKE
        fi
        if [[ "$_STATE" != "awake" ]] || [[ "$_is_new_wake" == true ]]; then
            handle_wake
        else
            # bad pages only fail when first read, which can be after handle_wake pass
            check_system_integrity
        fi
    fi
    # Block sleeping if there is an active TTY session and permissions require it
    if has_active_tty; then
        IDLE=$(get_idle_time)
        log_msg "Active TTY detected, skipping sleep. IDLE=$IDLE"
        continue
    fi
    IDLE=$(get_idle_time)
    # log_msg "Light path: IDLE=$IDLE wrangler=$(ioreg -n IODisplayWrangler | grep -o 'CurrentPowerState"=[0-9]*')"
    # Idle timeout check (lid-open idle path)
    if [[ "$IDLE" -gt "$IDLE_TIME_SEC" ]]; then
        get_battery_level
        # log assertion holders
        _holders=$(pmset -g assertions 2>/dev/null | sed -nE 's/^ *pid [0-9]+\(([^)]+)\).*(NoDisplaySleepAssertion|PreventUserIdleDisplaySleep) named: "([^"]*)".*/\1:\3/p' | sort -u | paste -sd, -)
        if [[ -n "$_holders" && "$is_video_override" == false ]]; then
            [[ "$_holders" != "$_IDLE_HELD_BY" ]] && log_msg "Idle for $IDLE seconds, but $_holders keeps the display on. Not sleeping (is_video_override=false)."
            _IDLE_HELD_BY=$_holders
            continue
        fi
        _IDLE_HELD_BY=""
        log_msg "Idle for $IDLE seconds${_holders:+ (display held on by $_holders)}. Recording battery at $BATT% and sleeping."
        _BATTERY_AT_SLEEP=$BATT
        sleep_now idle
    else
        _IDLE_HELD_BY=""
    fi
done