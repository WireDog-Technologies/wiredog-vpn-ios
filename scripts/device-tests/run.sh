#!/bin/bash
# WireDog iOS device tests: preflight, unit tests, then each device case on the test iPhone.
#
#   ./run.sh                    quick run (everyday)
#   ./run.sh --full             everything, including long waits
#   ./run.sh --only killswitch  one area or case ID (comma list: --only KS-1,count)
#   ./run.sh --preflight-only   checks only, no tests
#   ./run.sh --skip-unit        skip the Simulator unit tests
#   ./run.sh --force            keep going past failed preflight checks or unit tests
#   ./run.sh --list             print the cases a run would do (add --full / --only)
#
# Results go to results/<date-time>/: report.md, summary.tsv, and one folder per case with the
# xcodebuild log, the packet capture and the leak check. See README.md for setup.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
PROJECT="$REPO/wiredog-vpn.xcodeproj"
SCHEME="wiredog-vpn"
DERIVED="$HERE/results/derived"
INT_PREFIX="https://intapi.wiredogvpn.com/"

MODE=quick; ONLY=""; PREFLIGHT_ONLY=0; SKIP_UNIT=0; FORCE=0; LIST_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --full) MODE=full ;;
    --quick) MODE=quick ;;
    --only) ONLY="$2"; shift ;;
    --preflight-only) PREFLIGHT_ONLY=1 ;;
    --skip-unit) SKIP_UNIT=1 ;;
    --force) FORCE=1 ;;
    --list) LIST_ONLY=1 ;;
    -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1"; exit 2 ;;
  esac
  shift
done

if [ "$LIST_ONLY" -eq 1 ]; then
  # What a run with these options would do, without touching the phone.
  while IFS=$'\t' read -r ID AREA CMODE TEST ACCT START END LEAK OPTS NOTES; do
    case "$ID" in ''|\#*) continue ;; esac
    [ "$MODE" = quick ] && [ "$CMODE" = full ] && continue
    if [ -n "$ONLY" ] && ! echo ",$ONLY," | grep -q ",$ID,\|,$AREA,"; then continue; fi
    printf "%-8s %-7s %-60s %s\n" "$ID" "$CMODE" "$TEST" "$NOTES"
  done < "$HERE/cases.tsv"
  exit 0
fi

RUN_ID="$(date +%Y%m%d-%H%M%S)"
OUT="$HERE/results/$RUN_ID"
mkdir -p "$OUT/cases" "$DERIVED"
SUMMARY="$OUT/summary.tsv"
printf "id\ttest\tleak\tcount\tseconds\tnotes\n" > "$SUMMARY"
: > "$OUT/preflight.tsv"

log()  { echo "[$(date +%H:%M:%S)] $*" | tee -a "$OUT/run.log"; }
die()  { log "STOP: $*"; exit 1; }
wd()   { python3 "$HERE/tools/wd.py" "$@"; }
PRE_FAILS=0
pre_ok()   { log "  ok    $1"; printf "ok\t%s\t\n" "$1" >> "$OUT/preflight.tsv"; }
pre_warn() { log "  warn  $1: $2"; printf "warn\t%s\t%s\n" "$1" "$2" >> "$OUT/preflight.tsv"; }
pre_fail() { log "  FAIL  $1: $2"; printf "FAIL\t%s\t%s\n" "$1" "$2" >> "$OUT/preflight.tsv"; PRE_FAILS=$((PRE_FAILS + 1)); }

UDID=""; RVI=""
cleanup() {
  [ -n "$RVI" ] && [ -n "$UDID" ] && rvictl -x "$UDID" >/dev/null 2>&1
  jobs -p | xargs kill 2>/dev/null
}
trap cleanup EXIT

# Keep the Mac awake until this script ends.
caffeinate -dimsu -w $$ &

log "WireDog device tests, $MODE run $RUN_ID"

# ------------------------------------------------------------------ preflight: Mac
log "Preflight: Mac"
if pmset -g batt | grep -q "AC Power"; then pre_ok "Mac on AC power"; else pre_fail "Mac power" "plug in the charger"; fi
if XV=$(xcodebuild -version 2>/dev/null | head -1) && [ -n "$XV" ]; then pre_ok "$XV"; else pre_fail "Xcode" "xcodebuild not found"; fi
if command -v tshark >/dev/null; then pre_ok "tshark"; else pre_fail "tshark" "brew install --cask wireshark"; fi
if command -v ideviceinfo >/dev/null; then pre_ok "ideviceinfo"; else pre_fail "ideviceinfo" "brew install libimobiledevice"; fi
FREE_GB=$(df -g "$HERE" | awk 'NR==2 {print $4}')
if [ "${FREE_GB:-0}" -ge 5 ]; then pre_ok "disk: ${FREE_GB} GB free"; else pre_fail "disk" "${FREE_GB} GB free, need 5"; fi
OFFSET=$(sntp -t 3 time.apple.com 2>/dev/null | awk '/\+\/-/ {print $1; exit}' | tr -d '+-')
if [ -n "$OFFSET" ] && awk "BEGIN {exit !($OFFSET < 2)}"; then pre_ok "clock within ${OFFSET} s"
else pre_warn "clock" "could not confirm the clock is within 2 s (${OFFSET:-no answer})"; fi
if MSG=$(wd config-check 2>&1); then pre_ok "config.local.env"; else pre_fail "config" "$MSG"; fi
if [ -f "$HERE/config.local.env" ]; then set -a; . "$HERE/config.local.env"; set +a; fi

# ------------------------------------------------------------------ preflight: int
log "Preflight: int"
HOME_IP=""
if MSG=$(wd health 2>&1); then pre_ok "int backend ($MSG)"; else pre_fail "int backend" "$MSG"; fi
if MSG=$(wd admin-verify 2>&1); then pre_ok "admin key"; else pre_fail "admin key" "$MSG"; fi
if MSG=$(wd home-ip 2>&1); then HOME_IP="$MSG"; pre_ok "Mac public IP found"; else pre_fail "Mac public IP" "$MSG"; fi
if MSG=$(wd accounts-status 2>&1); then pre_ok "test accounts"; echo "$MSG" >> "$OUT/run.log"
else pre_fail "test accounts" "$MSG (set up with: python3 tools/wd.py accounts-setup)"; fi
N=$(wd servers-healthy 2>/dev/null); N=${N:-0}
if [ "$N" -gt 0 ] 2>/dev/null; then pre_ok "$N int VPN servers online"; else pre_fail "int VPN servers" "none online"; fi
if wd allow-ips > "$OUT/allow.txt" 2>>"$OUT/run.log"; then pre_ok "leak allow list: $(wc -l < "$OUT/allow.txt" | tr -d ' ') addresses"
else pre_fail "leak allow list" "could not list the VPN nodes"; fi

# ------------------------------------------------------------------ preflight: phone (from the Mac)
log "Preflight: phone"
xcrun devicectl list devices --json-output "$OUT/devices.json" >/dev/null 2>&1
if DEV=$(wd device-pick "$OUT/devices.json" 2>&1); then
  eval "$DEV"
  pre_ok "phone: $NAME, iOS $OS"
  if [ "$TRANSPORT" = "wired" ]; then pre_ok "connected by USB"; else pre_fail "USB" "connected over '$TRANSPORT'; plug in the cable"; fi
  if [ "$DEVMODE" = "enabled" ]; then pre_ok "Developer Mode on"; else pre_fail "Developer Mode" "status '$DEVMODE'"; fi
  EXT=$(ideviceinfo -u "$UDID" -q com.apple.mobile.battery -k ExternalConnected 2>/dev/null)
  LEVEL=$(ideviceinfo -u "$UDID" -q com.apple.mobile.battery -k BatteryCurrentCapacity 2>/dev/null)
  if [ "$EXT" = "true" ]; then pre_ok "phone on power, battery ${LEVEL:-?}%"; else pre_fail "phone power" "not on external power"; fi
  if [ "${LEVEL:-0}" -lt "${MIN_BATTERY:-30}" ] 2>/dev/null; then pre_fail "phone battery" "${LEVEL}%, below ${MIN_BATTERY:-30}%"; fi
  SIM=$(ideviceinfo -u "$UDID" -k SIMStatus 2>/dev/null)
  case "$SIM" in *NotInserted*|"") pre_ok "no SIM" ;; *) pre_warn "SIM" "$SIM; cellular traffic is not captured" ;; esac

  RVI_OUT=$(rvictl -s "$UDID" 2>&1)
  RVI=$(echo "$RVI_OUT" | grep -o 'interface rvi[0-9]*' | awk '{print $2}' | head -1)
  if [ -n "$RVI" ]; then
    tcpdump -i "$RVI" -w "$OUT/rvi-test.pcap" >/dev/null 2>"$OUT/rvi-test.err" &
    TP=$!; sleep 8; kill $TP 2>/dev/null; wait $TP 2>/dev/null
    NPK=$(tcpdump -r "$OUT/rvi-test.pcap" 2>/dev/null | wc -l | tr -d ' ')
    if [ "${NPK:-0}" -gt 0 ]; then pre_ok "USB capture on $RVI ($NPK packets in 8 s)"
    elif grep -qi "permission" "$OUT/rvi-test.err"; then pre_fail "USB capture" "tcpdump not allowed; install Wireshark's ChmodBPF"
    else pre_warn "USB capture" "$RVI started but saw no packets in 8 s; LK-0 will tell"; fi
  else
    pre_fail "USB capture" "rvictl: $RVI_OUT"
  fi
else
  pre_fail "phone" "$DEV"
fi

if [ "$PRE_FAILS" -gt 0 ] && [ "$FORCE" -eq 0 ]; then
  die "$PRE_FAILS preflight check(s) failed (see above). Fix them, or rerun with --force."
fi

# ------------------------------------------------------------------ unit tests
UNIT_RES="skipped"
if [ "$SKIP_UNIT" -eq 0 ] && [ "$PREFLIGHT_ONLY" -eq 0 ]; then
  log "Unit tests (Simulator)"
  SIM=$(wd sim-pick 2>&1) || die "No iPhone Simulator: $SIM"
  xcodebuild test -project "$PROJECT" -scheme "$SCHEME" -destination "id=$SIM" \
    -only-testing:wiredog-vpnTests -resultBundlePath "$OUT/unit.xcresult" > "$OUT/unit.log" 2>&1 < /dev/null
  UNIT_RC=$?
  grep -E "Executed [0-9]+ tests|Test run with [0-9]+ test|\*\* TEST (SUCCEEDED|FAILED)" "$OUT/unit.log" | tail -3 | tee -a "$OUT/run.log"
  if [ $UNIT_RC -eq 0 ]; then UNIT_RES="pass"
  else
    UNIT_RES="FAIL"
    [ "$FORCE" -eq 0 ] && die "Unit tests failed (unit.log). Fix them, or rerun with --force."
  fi
fi

# ------------------------------------------------------------------ build for the phone
[ -n "$UDID" ] || die "No phone to test on."
log "Building for the phone"
xcodebuild build-for-testing -project "$PROJECT" -scheme "$SCHEME" -configuration Debug \
  -destination "id=$UDID" -derivedDataPath "$DERIVED" -allowProvisioningUpdates \
  > "$OUT/build.log" 2>&1 < /dev/null || die "Build failed (build.log)."
XCTESTRUN=$(ls -t "$DERIVED"/Build/Products/*.xctestrun 2>/dev/null | head -1)
[ -n "$XCTESTRUN" ] || die "No .xctestrun file after the build."
API_URL=$(plutil -extract WireDogAPIBaseURL raw "$DERIVED/Build/Products/Debug-iphoneos/wiredog-vpn.app/Info.plist" 2>/dev/null)
case "$API_URL" in
  "$INT_PREFIX"*) pre_ok "app build uses int ($API_URL)" ;;
  *) die "The Debug build points at '$API_URL', not int. Check Config-Debug.xcconfig." ;;
esac

export TEST_RUNNER_WD_DEVICE_RUN=1
export TEST_RUNNER_WD_INT_API="${INT_API_BASE:-}"
export TEST_RUNNER_WD_HOME_IP="$HOME_IP"
export TEST_RUNNER_WD_MODE="$MODE"

run_xctest() { # test (Class/method), log file, result bundle
  xcodebuild test-without-building -xctestrun "$XCTESTRUN" -destination "id=$UDID" \
    -only-testing:"wiredog-vpnUITests/$1" -resultBundlePath "$3" > "$2" 2>&1 < /dev/null
}

# ------------------------------------------------------------------ preflight: phone settings
log "Preflight: phone settings"
eval "$(wd account-env T1)"
if run_xctest PhonePreflightTests/testReadPhoneSettings "$OUT/phone-preflight.log" "$OUT/phone-preflight.xcresult"; then
  grep -o 'WDCHECK .*' "$OUT/phone-preflight.log" | sed 's/^WDCHECK //' > "$OUT/phone-checks.txt"
  val() { grep "^$1 " "$OUT/phone-checks.txt" | head -1 | cut -d' ' -f2-; }
  WIFI=$(val wifi)
  case "$WIFI" in *"${HOME_WIFI_SSID:-(not set)}"*) pre_ok "phone on $HOME_WIFI_SSID" ;; *) pre_fail "phone Wi-Fi" "Settings shows '$WIFI'" ;; esac
  if [ "$(val vpn-switch)" != "1" ]; then pre_ok "no VPN connected"; else pre_fail "VPN" "a VPN is on; turn it off"; fi
  case "$(val auto-lock)" in *Never*) pre_ok "auto-lock Never" ;; *) pre_fail "auto-lock" "'$(val auto-lock)'; set it to Never" ;; esac
  if [ "$(val low-power)" = "0" ]; then pre_ok "Low Power Mode off"; else pre_fail "Low Power Mode" "'$(val low-power)'"; fi
  NLC=$(val nlc)
  case "$NLC" in
    absent) pre_fail "Network Link Conditioner" "not found under Settings > Developer" ;;
    *"| On"*|*" On") pre_fail "Network Link Conditioner" "it is on ('$NLC')" ;;
    *) pre_ok "Network Link Conditioner off" ;;
  esac
  PIP=$(val public-ip)
  if [ "$PIP" = "$HOME_IP" ]; then pre_ok "phone is on the same network as the Mac"
  else pre_fail "phone network" "phone's public IP differs from the Mac's ('$PIP')"; fi
else
  pre_fail "phone test runner" "the preflight test did not run (passcode on, or signing). See phone-preflight.log"
fi
if [ "$PRE_FAILS" -gt 0 ] && [ "$FORCE" -eq 0 ]; then
  die "$PRE_FAILS preflight check(s) failed. Fix them, or rerun with --force."
fi
[ "$PREFLIGHT_ONLY" -eq 1 ] && { log "Preflight done."; exit 0; }

# ------------------------------------------------------------------ device cases
#
# cases.tsv columns: id, area, mode (quick | full | manual), test, account, start_count, end_count,
# leak (none | steady | guard | expect-leak), options, notes.
#
# test: one UI test (Class/method), or steps joined by ">": UI tests and Mac actions
#   (reboot, wait:SECONDS), for example RebootTests/testBefore>reboot>RebootTests/testAfter.
# options (semicolon list): profile=P0..P3 (passed to the test), repeat=N, timeout=SECONDS,
#   also=ID:COUNT (a second account, set to COUNT before and checked after).

CHECKER_OK=""
STOPPED=0
CASE_TIMEOUT_DEFAULT=900
[ "$MODE" = full ] && CASE_TIMEOUT_DEFAULT=2700

opt() { # options string, key -> value
  echo "$1" | tr ';' '\n' | awk -F= -v k="$2" '$1 == k {print $2; exit}'
}

in_only() { # id area
  [ -z "$ONLY" ] && return 0
  echo ",$ONLY," | grep -q ",$1,\|,$2,"
}

selected() { # id area mode
  [ "$3" = manual ] && return 1
  [ "$MODE" = quick ] && [ "$3" = full ] && return 1
  in_only "$1" "$2" && return 0
  # Test 0 comes along whenever a selected case needs leak checks.
  [ "$1" = "LK-0" ] && [ "$NEED_LEAK" -eq 1 ] && return 0
  return 1
}

NEED_LEAK=0
while IFS=$'\t' read -r ID AREA CMODE TEST ACCT START END LEAK OPTS NOTES; do
  case "$ID" in ''|\#*) continue ;; esac
  [ "$CMODE" = manual ] && continue
  [ "$MODE" = quick ] && [ "$CMODE" = full ] && continue
  if [ "$LEAK" != none ] && [ "$ID" != "LK-0" ] && in_only "$ID" "$AREA"; then NEED_LEAK=1; fi
done < "$HERE/cases.tsv"

start_capture_interface() {
  rvictl -x "$UDID" >/dev/null 2>&1
  RVI=$(rvictl -s "$UDID" 2>&1 | grep -o 'interface rvi[0-9]*' | awk '{print $2}' | head -1)
}

kill_extension() {
  xcrun devicectl device info processes --device "$UDID" --json-output "$CASE_DIR/processes.json" >/dev/null 2>&1 || return 1
  local pid
  pid=$(wd ext-pid "$CASE_DIR/processes.json" 2>>"$CASE_DIR/case.log") || return 1
  xcrun devicectl device process signal --device "$UDID" --pid "$pid" --signal SIGKILL >> "$CASE_DIR/case.log" 2>&1
}

reboot_phone() {
  log "    rebooting the phone"
  idevicediagnostics -u "$UDID" restart >> "$CASE_DIR/case.log" 2>&1 || return 1
  sleep 30
  local waited=30
  until ideviceinfo -u "$UDID" -k ProductVersion >/dev/null 2>&1; do
    sleep 10; waited=$((waited + 10))
    [ $waited -ge 420 ] && { log "    phone did not come back within 7 minutes"; return 1; }
  done
  # Let iOS finish starting (and on-demand bring the tunnel up) before the next step.
  sleep 60
  start_capture_interface
  log "    phone back after about $((waited + 60)) s"
}

handle_requests() { # log file, account, counter file
  local n handled action requests
  # Each request carries its own timestamp, so a line Xcode prints twice is acted on once.
  requests=$(grep -o 'WDREQUEST [a-z-]* [0-9.]*' "$1" 2>/dev/null | awk '!seen[$0]++')
  n=$(printf "%s" "$requests" | grep -c 'WDREQUEST'); n=${n:-0}
  handled=$(cat "$3")
  while [ "$handled" -lt "$n" ]; do
    handled=$((handled + 1))
    action=$(printf "%s\n" "$requests" | sed -n "${handled}p" | awk '{print $2}')
    case "$action" in
      revoke|restore)
        if wd "$action" "$2" >> "$CASE_DIR/case.log" 2>&1; then log "    $action $2: done"; else log "    $action $2: FAILED"; fi ;;
      kill-extension)
        if kill_extension; then log "    tunnel extension stopped"; else log "    could not stop the tunnel extension"; fi ;;
      recovery-used)
        wd recovery-used "$2" >> "$CASE_DIR/case.log" 2>&1 ;;
      *) log "    unknown request '$action'" ;;
    esac
  done
  echo "$handled" > "$3"
}

# Device problems that say nothing about the app; worth one more try.
INFRA_ERRORS='device is locked|Failed to prepare device|Timed out while|Unable to launch|Lost connection to test|test runner exited|is busy|Failed to install or launch the test runner|could not be contacted'

run_step_test() { # test, log, result bundle, timeout seconds; sets STEP_RC (124 = timed out)
  local t0 xpid
  echo 0 > "$CASE_DIR/.requests"
  t0=$(date +%s)
  run_xctest "$1" "$2" "$3" &
  xpid=$!
  STEP_RC=""
  while kill -0 $xpid 2>/dev/null; do
    handle_requests "$2" "$ACCT" "$CASE_DIR/.requests"
    if [ $(( $(date +%s) - t0 )) -ge "$4" ]; then
      log "    timed out after $4 s; stopping it"
      pkill -TERM -P $xpid 2>/dev/null; kill $xpid 2>/dev/null; sleep 5; pkill -KILL -P $xpid 2>/dev/null
      STEP_RC=124
      break
    fi
    sleep 2
  done
  wait $xpid 2>/dev/null; local rc=$?
  [ -z "$STEP_RC" ] && STEP_RC=$rc
  handle_requests "$2" "$ACCT" "$CASE_DIR/.requests"
}

# Puts the phone back to a known state after a case that did not pass.
recover_phone() {
  log "    recovering the phone"
  rvictl -l 2>/dev/null | grep -q "$UDID" || start_capture_interface
  ( CASE_DIR="$CASE_DIR/recovery"; mkdir -p "$CASE_DIR"
    run_step_test RecoveryTests/testReturnToCleanState "$CASE_DIR/xcodebuild.log" "$CASE_DIR/result.xcresult" 300 )
}

export_failure_screens() { # result bundle, folder
  [ -d "$1" ] || return
  xcrun xcresulttool export attachments --path "$1" --output-path "$2" >/dev/null 2>&1 \
    || xcrun xcresulttool export attachments --legacy --path "$1" --output-path "$2" >/dev/null 2>&1
}

run_case() { # run label (ID, or ID#n for repeats)
  local label="$1"
  CASE_DIR="$OUT/cases/$label"
  mkdir -p "$CASE_DIR"
  log "$label $TEST ($NOTES)"
  local t0 lrc cap_pid="" test_res="pass" leak_res count_res notes="" n step i timeout also also_id also_count
  t0=$(date +%s)
  timeout=$(opt "$OPTS" timeout); timeout=${timeout:-$CASE_TIMEOUT_DEFAULT}
  also=$(opt "$OPTS" also); also_id=${also%%:*}; also_count=${also#*:}

  if ! wd count-set "$ACCT" "$START" >> "$CASE_DIR/case.log" 2>&1 \
     || { [ -n "$also" ] && ! wd count-set "$also_id" "$also_count" >> "$CASE_DIR/case.log" 2>&1; }; then
    log "  Could not set the device count. Stopping, since later cases would start from an unknown state."
    STOPPED=1
    return
  fi
  eval "$(wd account-env "$ACCT")"
  if [ -n "$also" ]; then eval "$(wd account-env "$also_id" TEST_RUNNER_WD_ACCOUNT2_)"; fi
  export TEST_RUNNER_WD_PROFILE="$(opt "$OPTS" profile)"
  export TEST_RUNNER_WD_CASE="$label"

  if [ "$LEAK" != none ] && [ -n "$RVI" ]; then
    tcpdump -i "$RVI" -U -w "$CASE_DIR/capture.pcap" >/dev/null 2>>"$CASE_DIR/case.log" &
    cap_pid=$!
    sleep 2
  fi

  i=0
  for step in $(echo "$TEST" | tr '>' ' '); do
    i=$((i + 1))
    case "$step" in
      reboot)
        reboot_phone || { test_res="FAIL"; notes="the phone did not come back after the reboot"; break; } ;;
      wait:*)
        sleep "${step#wait:}" ;;
      *)
        run_step_test "$step" "$CASE_DIR/step$i.log" "$CASE_DIR/step$i.xcresult" "$timeout"
        if [ "$STEP_RC" -ne 0 ] && [ "$STEP_RC" -ne 124 ] && grep -qE "$INFRA_ERRORS" "$CASE_DIR/step$i.log"; then
          log "    device problem, trying once more"
          mv "$CASE_DIR/step$i.log" "$CASE_DIR/step$i-try1.log"; rm -rf "$CASE_DIR/step$i.xcresult"
          sleep 20
          run_step_test "$step" "$CASE_DIR/step$i.log" "$CASE_DIR/step$i.xcresult" "$timeout"
        fi
        cat "$CASE_DIR/step$i.log" >> "$CASE_DIR/xcodebuild.log"
        if [ "$STEP_RC" -eq 124 ]; then test_res="TIMEOUT"; notes="step $step ran past $timeout s"; break
        elif [ "$STEP_RC" -ne 0 ]; then
          test_res="FAIL"
          notes=$(grep -E "error: |failed - |XCTAssert" "$CASE_DIR/step$i.log" | head -2 | tr '\t\n' '  ' | cut -c1-300)
          export_failure_screens "$CASE_DIR/step$i.xcresult" "$CASE_DIR/screens"
          break
        fi ;;
    esac
  done
  # Never leave an account revoked for the next case.
  [ "$AREA" = account ] && wd restore "$ACCT" >> "$CASE_DIR/case.log" 2>&1

  if [ -n "$cap_pid" ]; then sleep 2; kill $cap_pid 2>/dev/null; wait $cap_pid 2>/dev/null; fi
  grep -o 'WDMARK [^ ]* [0-9.]*' "$CASE_DIR/xcodebuild.log" 2>/dev/null | sed 's/^WDMARK //' > "$CASE_DIR/marks.txt"

  if [ "$LEAK" = none ]; then
    leak_res="n/a"
  elif [ -z "$cap_pid" ]; then
    leak_res="not judged (no capture)"
  else
    # LAN Access stays on in every case, so local network traffic is allowed.
    python3 "$HERE/tools/leakcheck.py" --pcap "$CASE_DIR/capture.pcap" --marks "$CASE_DIR/marks.txt" \
      --mode "$LEAK" --allow "$OUT/allow.txt" --lan --json "$CASE_DIR/leaks.json" > "$CASE_DIR/leakcheck.txt" 2>&1
    lrc=$?
    if [ "$LEAK" = expect-leak ]; then
      if [ $lrc -eq 0 ]; then leak_res="checker sees direct traffic: ok"; CHECKER_OK=1
      else leak_res="CHECKER BLIND"; CHECKER_OK=0; fi
    elif [ "$CHECKER_OK" != "1" ]; then
      leak_res="not judged (LK-0 did not prove the checker)"
    else
      case $lrc in 0) leak_res="pass" ;; 1) leak_res="LEAK" ;; *) leak_res="not judged" ;; esac
    fi
    head -1 "$CASE_DIR/leakcheck.txt" >> "$CASE_DIR/case.log"
  fi

  count_res="n/a"
  if [ "$END" != "-" ]; then
    n=$(wd count-get "$ACCT" 2>>"$CASE_DIR/case.log")
    count_res=$(judge_count "$n" "$END")
  fi
  if [ -n "$also" ]; then
    n=$(wd count-get "$also_id" 2>>"$CASE_DIR/case.log")
    count_res="$count_res; $also_id $(judge_count "$n" "$also_count")"
  fi

  local secs=$(( $(date +%s) - t0 ))
  log "  test: $test_res | leak: $leak_res | count: $count_res | ${secs} s"
  printf "%s\t%s\t%s\t%s\t%s\t%s\n" "$label" "$test_res" "$leak_res" "$count_res" "$secs" "$notes" >> "$SUMMARY"

  if [ "$test_res" != "pass" ] || echo "$leak_res$count_res" | grep -qE "LEAK|RELEASE"; then
    recover_phone
  fi
}

judge_count() { # read value, expected
  if [ -z "$1" ]; then echo "not read"
  elif [ "$1" = "$2" ]; then echo "ok ($1)"
  elif [ "$1" -gt "$2" ]; then echo "SLOT NOT RELEASED ($1, expected $2)"
  else echo "DOUBLE RELEASE ($1, expected $2)"; fi
}

MANUAL_LIST="$OUT/manual.txt"
: > "$MANUAL_LIST"
while IFS=$'\t' read -r ID AREA CMODE TEST ACCT START END LEAK OPTS NOTES <&3; do
  case "$ID" in ''|\#*) continue ;; esac
  if [ "$CMODE" = manual ]; then in_only "$ID" "$AREA" && echo "- $ID: $NOTES" >> "$MANUAL_LIST"; continue; fi
  selected "$ID" "$AREA" "$CMODE" || continue
  REPEAT=$(opt "$OPTS" repeat); REPEAT=${REPEAT:-1}
  if [ "$REPEAT" -le 1 ]; then
    run_case "$ID"
  else
    r=1
    while [ $r -le "$REPEAT" ] && [ "$STOPPED" -eq 0 ]; do run_case "$ID#$r"; r=$((r + 1)); done
  fi
  [ "$STOPPED" -eq 1 ] && break
done 3< "$HERE/cases.tsv"

# ------------------------------------------------------------------ report
FAILS=$(awk -F'\t' 'NR > 1 && ($2 != "pass" || $3 ~ /LEAK|BLIND/ || $4 ~ /RELEASE/)' "$SUMMARY" | wc -l | tr -d ' ')
TOTAL=$(($(wc -l < "$SUMMARY") - 1))
{
  echo "# WireDog device test run $RUN_ID"
  echo
  echo "Mode: $MODE. Phone: ${NAME:-?}, iOS ${OS:-?}. Backend: $API_URL. Unit tests: $UNIT_RES."
  echo "Cases run: $TOTAL. Cases with a problem: $FAILS.$([ "$STOPPED" -eq 1 ] && echo ' The run STOPPED early: a device count reset failed.')"
  echo
  echo "## Preflight"
  echo
  echo "| Result | Check | Detail |"
  echo "| --- | --- | --- |"
  awk -F'\t' '{printf "| %s | %s | %s |\n", $1, $2, $3}' "$OUT/preflight.tsv"
  echo
  echo "## Cases"
  echo
  echo "| ID | Test | Leak check | Device count | Seconds | Notes |"
  echo "| --- | --- | --- | --- | --- | --- |"
  awk -F'\t' 'NR > 1 {printf "| %s | %s | %s | %s | %s | %s |\n", $1, $2, $3, $4, $5, $6}' "$SUMMARY"
  echo
  echo "Failure screenshots, logs and captures: cases/<ID>/."
  echo
  echo "## Still checked by hand"
  echo
  cat "$MANUAL_LIST"
} > "$OUT/report.md"

log "Done: $TOTAL case(s), $FAILS with a problem. Report: $OUT/report.md"
column -t -s $'\t' "$SUMMARY"
[ "$FAILS" -eq 0 ] && [ "$STOPPED" -eq 0 ]
