#!/bin/bash
set -euo pipefail

# End-to-end verification that pre/post-execution callbacks wake up the Dart VM
# and execute even after the app process has been killed (SIGKILL).
#
# Usage:
#   ./killed_app_callback_runner.sh --ios
#   ./killed_app_callback_runner.sh --android
#   ./killed_app_callback_runner.sh --logical --ios
#   ./killed_app_callback_runner.sh --resume --android
#   ./killed_app_callback_runner.sh          # runs both iOS and Android

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXAMPLE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_DIR="$(cd "$EXAMPLE_DIR/.." && pwd)"
cd "$EXAMPLE_DIR"

RUN_IOS=false
RUN_ANDROID=false
LOGICAL_MODE=false
RESUME_MODE=false
IOS_DEVICE_ID=""
ANDROID_DEVICE_ID=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ios|-i)
      RUN_IOS=true
      shift
      ;;
    --android|-a)
      RUN_ANDROID=true
      shift
      ;;
    --logical|-l)
      LOGICAL_MODE=true
      shift
      ;;
    --resume|-r)
      RESUME_MODE=true
      shift
      ;;
    --ios-device)
      IOS_DEVICE_ID="$2"
      shift 2
      ;;
    --android-device)
      ANDROID_DEVICE_ID="$2"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [ "$RUN_IOS" = false ] && [ "$RUN_ANDROID" = false ]; then
  RUN_IOS=true
  RUN_ANDROID=true
fi

if [ -d "$REPO_DIR/.venv" ]; then
  PYTHON_EXEC="$REPO_DIR/.venv/bin/python3"
elif [ -d "$EXAMPLE_DIR/.venv" ]; then
  PYTHON_EXEC="$EXAMPLE_DIR/.venv/bin/python3"
else
  PYTHON_EXEC="python3"
fi

SERVER_URL="http://127.0.0.1:8080"
SERVER_STARTED=false

cleanup() {
  if [ "$SERVER_STARTED" = true ]; then
    echo "Shutting down test server..."
    curl -s -X POST "$SERVER_URL/shutdown" > /dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

if curl --output /dev/null --silent --head --fail "$SERVER_URL"; then
  echo "Test server is already running."
else
  echo "Starting test server..."
  "$PYTHON_EXEC" "$REPO_DIR/test_server/test_server.py" > /dev/null 2>&1 &
  for _ in {1..15}; do
    sleep 1
    if curl --output /dev/null --silent --head --fail "$SERVER_URL"; then
      SERVER_STARTED=true
      echo "Test server up."
      break
    fi
  done
  if [ "$SERVER_STARTED" = false ]; then
    echo "Failed to start test server." >&2
    exit 1
  fi
fi

clear_events() {
  curl -s -X POST "$SERVER_URL/callback_events/clear" > /dev/null
}

wait_for_event() {
  local event_name="$1"
  local timeout_sec="$2"
  local expected_task_id="${3:-}"
  local deadline=$(( $(date +%s) + timeout_sec ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    local events_json
    events_json=$(curl -s "$SERVER_URL/callback_events")
    local match
    match=$("$PYTHON_EXEC" -c "
import json, sys
events = json.loads(sys.argv[1])
target = sys.argv[2]
expected_task_id = sys.argv[3]
for e in events:
    if e.get('event') == target and (not expected_task_id or e.get('taskId') == expected_task_id):
        print(json.dumps(e))
        sys.exit(0)
sys.exit(1)
" "$events_json" "$event_name" "$expected_task_id" 2>/dev/null || true)
    if [ -n "$match" ]; then
      echo "$match"
      return 0
    fi
    sleep 0.5
  done
  return 1
}

json_field() {
  local json_str="$1"
  local field="$2"
  "$PYTHON_EXEC" -c "import json, sys; print(json.loads(sys.argv[1]).get(sys.argv[2], ''))" "$json_str" "$field"
}

run_ios_killed_test() {
  echo ""
  echo "=== Running iOS Simulator Killed-App Callback E2E Test ==="
  local bundle_id="com.bbflight.fileDownloaderExample"
  if [ -z "$IOS_DEVICE_ID" ]; then
    IOS_DEVICE_ID=$(xcrun simctl list devices booted -j | "$PYTHON_EXEC" -c "
import json, sys
data = json.load(sys.stdin)
for runtime, devs in data.get('devices', {}).items():
    for d in devs:
        if d.get('state') == 'Booted':
            print(d['udid'])
            sys.exit(0)
" || true)
  fi
  if [ -z "$IOS_DEVICE_ID" ]; then
    echo "No booted iOS simulator found." >&2
    return 1
  fi
  echo "Using iOS simulator: $IOS_DEVICE_ID"

  local driver_target="integration_test/killed_app_callback_driver.dart"
  local completion_event="onTaskFinished"
  if [ "$LOGICAL_MODE" = true ]; then
    driver_target="integration_test/killed_app_logical_task_driver.dart"
    completion_event="logical_complete"
  fi

  clear_events
  echo "Building iOS simulator app with $driver_target..."
  flutter build ios --simulator --debug -t "$driver_target"

  local app_path="$EXAMPLE_DIR/build/ios/iphonesimulator/Runner.app"
  if [ ! -d "$app_path" ]; then
    echo "Built app not found at $app_path" >&2
    return 1
  fi

  xcrun simctl terminate "$IOS_DEVICE_ID" "$bundle_id" > /dev/null 2>&1 || true
  xcrun simctl uninstall "$IOS_DEVICE_ID" "$bundle_id" > /dev/null 2>&1 || true
  xcrun simctl install "$IOS_DEVICE_ID" "$app_path"
  echo "Launching app (without debugger)..."
  xcrun simctl launch "$IOS_DEVICE_ID" "$bundle_id"

  local enqueued_json
  if ! enqueued_json=$(wait_for_event "enqueued" 30); then
    echo "Timed out waiting for 'enqueued' event on iOS" >&2
    return 1
  fi
  local app_pid task_id enqueued_ok
  app_pid=$(json_field "$enqueued_json" "pid")
  task_id=$(json_field "$enqueued_json" "taskId")
  enqueued_ok=$(json_field "$enqueued_json" "enqueued")
  echo "App enqueued taskId=$task_id (enqueued=$enqueued_ok) in appPid=$app_pid"
  if [ "$enqueued_ok" != "True" ]; then
    echo "Task failed to enqueue on iOS" >&2
    return 1
  fi

  # Allow initial URLSession scheduling & onTaskStart before killing
  sleep 2
  echo "Sending SIGKILL to iOS app process pid=$app_pid..."
  kill -9 "$app_pid" 2>/dev/null || true
  sleep 1
  if kill -0 "$app_pid" 2>/dev/null; then
    echo "Process $app_pid is still alive after SIGKILL!" >&2
    return 1
  fi
  echo "Confirmed appPid=$app_pid is dead. Waiting for background URLSession relaunch & onTaskFinished..."

  local finished_json
  local ios_timeout=60
  if [ "$LOGICAL_MODE" = true ]; then
    ios_timeout=120
  fi
  if ! finished_json=$(wait_for_event "$completion_event" "$ios_timeout" "$task_id"); then
    echo "Timed out waiting for '$completion_event' after killing iOS app. Events so far:" >&2
    curl -s "$SERVER_URL/callback_events" >&2
    echo "" >&2
    return 1
  fi

  local callback_pid status finished_task_id
  callback_pid=$(json_field "$finished_json" "pid")
  status=$(json_field "$finished_json" "status")
  finished_task_id=$(json_field "$finished_json" "taskId")
  echo "Received $completion_event: taskId=$finished_task_id status=$status callbackPid=$callback_pid (appPid=$app_pid)"

  if [ "$finished_task_id" != "$task_id" ] || [ "$status" != "complete" ]; then
    echo "Unexpected $completion_event payload on iOS: $finished_json" >&2
    return 1
  fi
  if [ "$LOGICAL_MODE" = false ]; then
    local code
    code=$(json_field "$finished_json" "responseStatusCode")
    if [ "$code" != "200" ]; then
      echo "Unexpected responseStatusCode=$code on iOS: $finished_json" >&2
      return 1
    fi
  else
    local phase1_json phase1_pid
    if ! phase1_json=$(wait_for_event "logical_phase1_done" 5 "$task_id"); then
      echo "Missing 'logical_phase1_done' event on iOS" >&2
      return 1
    fi
    phase1_pid=$(json_field "$phase1_json" "pid")
    if [ "$phase1_pid" = "$app_pid" ] || [ -z "$phase1_pid" ]; then
      echo "Expected phase1 handler to run in new headless process pid != $app_pid, got $phase1_pid" >&2
      return 1
    fi
  fi
  if [ "$callback_pid" = "$app_pid" ] || [ -z "$callback_pid" ]; then
    echo "Expected callback to run in a new headless process pid != $app_pid, got $callback_pid" >&2
    return 1
  fi
  echo "SUCCESS (iOS): Killed appPid=$app_pid, headless callbackPid=$callback_pid executed $completion_event!"
}

run_android_killed_test() {
  echo ""
  echo "=== Running Android Emulator Killed-App Callback E2E Test ==="
  local pkg="com.bbflight.background_downloader_example"
  if [ -z "$ANDROID_DEVICE_ID" ]; then
    ANDROID_DEVICE_ID=$(adb devices | awk 'NR>1 && $2=="device" {print $1; exit}')
  fi
  if [ -z "$ANDROID_DEVICE_ID" ]; then
    echo "No booted Android device/emulator found." >&2
    return 1
  fi
  echo "Using Android device: $ANDROID_DEVICE_ID"

  local driver_target="integration_test/killed_app_callback_driver.dart"
  local completion_event="onTaskFinished"
  if [ "$LOGICAL_MODE" = true ]; then
    driver_target="integration_test/killed_app_logical_task_driver.dart"
    completion_event="logical_complete"
  fi

  clear_events
  echo "Building Android debug APK with $driver_target..."
  flutter build apk --debug -t "$driver_target"

  local apk_path="$EXAMPLE_DIR/build/app/outputs/flutter-apk/app-debug.apk"
  if [ ! -f "$apk_path" ]; then
    echo "Built APK not found at $apk_path" >&2
    return 1
  fi

  adb -s "$ANDROID_DEVICE_ID" shell am force-stop "$pkg" || true
  adb -s "$ANDROID_DEVICE_ID" install -r "$apk_path"
  adb -s "$ANDROID_DEVICE_ID" shell dumpsys deviceidle whitelist "+$pkg" > /dev/null 2>&1 || true
  echo "Launching Android MainActivity..."
  adb -s "$ANDROID_DEVICE_ID" shell am start -n "$pkg/.example.MainActivity"

  local enqueued_json
  if ! enqueued_json=$(wait_for_event "enqueued" 45); then
    echo "Timed out waiting for 'enqueued' event on Android" >&2
    return 1
  fi
  local app_pid task_id enqueued_ok
  app_pid=$(json_field "$enqueued_json" "pid")
  task_id=$(json_field "$enqueued_json" "taskId")
  enqueued_ok=$(json_field "$enqueued_json" "enqueued")
  echo "App enqueued taskId=$task_id (enqueued=$enqueued_ok) in appPid=$app_pid"
  if [ "$enqueued_ok" != "True" ]; then
    echo "Task failed to enqueue on Android" >&2
    return 1
  fi

  # Move to background and wait briefly for WorkManager to start the download, then kill process without force-stop
  adb -s "$ANDROID_DEVICE_ID" shell input keyevent KEYCODE_HOME
  sleep 2
  echo "Killing Android app process pid=$app_pid via run-as (without force-stop)..."
  adb -s "$ANDROID_DEVICE_ID" shell run-as "$pkg" kill -9 "$app_pid" || \
    adb -s "$ANDROID_DEVICE_ID" shell kill -9 "$app_pid" || true
  sleep 1
  local remaining_pid
  remaining_pid=$(adb -s "$ANDROID_DEVICE_ID" shell pidof "$pkg" | tr -d '\r' || true)
  echo "pidof $pkg immediately after kill: '${remaining_pid}'"

  local finished_json
  if ! finished_json=$(wait_for_event "$completion_event" 35 "$task_id"); then
    echo "Job still pending after 35s; forcing WorkManager JobScheduler dispatch..."
    local job_id
    job_id=$("$PYTHON_EXEC" -c "
import re, subprocess, sys
out = subprocess.check_output(['adb', '-s', sys.argv[1], 'shell', 'dumpsys', 'jobscheduler'], text=True, errors='ignore')
matches = re.findall(r'androidx\.work\.systemjobscheduler:u0a\d+/(\d+):[^\n]*' + re.escape(sys.argv[2]) + '/', out)
print(matches[-1] if matches else '0')
" "$ANDROID_DEVICE_ID" "$pkg" 2>/dev/null || echo "0")
    adb -s "$ANDROID_DEVICE_ID" shell cmd jobscheduler run -f -n androidx.work.systemjobscheduler "$pkg" "$job_id" || true
    if ! finished_json=$(wait_for_event "$completion_event" 60 "$task_id"); then
      echo "Timed out waiting for '$completion_event' after killing Android app. Events:" >&2
      curl -s "$SERVER_URL/callback_events" >&2
      echo "" >&2
      adb -s "$ANDROID_DEVICE_ID" shell dumpsys jobscheduler | grep -A 20 "$pkg" | head -n 40 >&2 || true
      return 1
    fi
  fi

  local callback_pid status finished_task_id
  callback_pid=$(json_field "$finished_json" "pid")
  status=$(json_field "$finished_json" "status")
  finished_task_id=$(json_field "$finished_json" "taskId")
  echo "Received $completion_event: taskId=$finished_task_id status=$status callbackPid=$callback_pid (appPid=$app_pid)"

  if [ "$finished_task_id" != "$task_id" ] || [ "$status" != "complete" ]; then
    echo "Unexpected $completion_event payload on Android: $finished_json" >&2
    return 1
  fi
  if [ "$LOGICAL_MODE" = false ]; then
    local code
    code=$(json_field "$finished_json" "responseStatusCode")
    if [ "$code" != "200" ]; then
      echo "Unexpected responseStatusCode=$code on Android: $finished_json" >&2
      return 1
    fi
  else
    local phase1_json phase1_pid
    if ! phase1_json=$(wait_for_event "logical_phase1_done" 5 "$task_id"); then
      echo "Missing 'logical_phase1_done' event on Android" >&2
      return 1
    fi
    phase1_pid=$(json_field "$phase1_json" "pid")
    if [ "$phase1_pid" = "$app_pid" ] || [ -z "$phase1_pid" ]; then
      echo "Expected phase1 handler to run in new headless process pid != $app_pid, got $phase1_pid" >&2
      return 1
    fi
  fi
  if [ "$callback_pid" = "$app_pid" ] || [ -z "$callback_pid" ]; then
    echo "Expected callback to run in a new headless process pid != $app_pid, got $callback_pid" >&2
    return 1
  fi
  echo "SUCCESS (Android): Killed appPid=$app_pid, headless callbackPid=$callback_pid executed $completion_event!"
}

run_ios_killed_resume_test() {
  echo ""
  echo "=== Running iOS Simulator Killed-App Pause -> Kill -> Start -> Resume E2E Test ==="
  local bundle_id="com.bbflight.fileDownloaderExample"
  if [ -z "$IOS_DEVICE_ID" ]; then
    IOS_DEVICE_ID=$(xcrun simctl list devices booted -j | "$PYTHON_EXEC" -c "
import json, sys
data = json.load(sys.stdin)
for runtime, devs in data.get('devices', {}).items():
    for d in devs:
        if d.get('state') == 'Booted':
            print(d['udid'])
            sys.exit(0)
" || true)
  fi
  if [ -z "$IOS_DEVICE_ID" ]; then
    echo "No booted iOS simulator found." >&2
    return 1
  fi
  echo "Using iOS simulator: $IOS_DEVICE_ID"

  local driver_target="integration_test/killed_app_resume_driver.dart"
  clear_events
  echo "Building iOS simulator app with $driver_target..."
  flutter build ios --simulator --debug -t "$driver_target"

  local app_path="$EXAMPLE_DIR/build/ios/iphonesimulator/Runner.app"
  if [ ! -d "$app_path" ]; then
    echo "Built app not found at $app_path" >&2
    return 1
  fi

  xcrun simctl terminate "$IOS_DEVICE_ID" "$bundle_id" > /dev/null 2>&1 || true
  xcrun simctl uninstall "$IOS_DEVICE_ID" "$bundle_id" > /dev/null 2>&1 || true
  xcrun simctl install "$IOS_DEVICE_ID" "$app_path"
  echo "Phase 1: Launching app to start and pause download..."
  xcrun simctl launch "$IOS_DEVICE_ID" "$bundle_id"

  local paused_json
  if ! paused_json=$(wait_for_event "paused" 60); then
    echo "Timed out waiting for 'paused' event on iOS. Events:" >&2
    curl -s "$SERVER_URL/callback_events" >&2
    echo "" >&2
    return 1
  fi
  local app_pid task_id
  app_pid=$(json_field "$paused_json" "pid")
  task_id=$(json_field "$paused_json" "taskId")
  echo "Paused taskId=$task_id in appPid=$app_pid; killing app..."

  xcrun simctl terminate "$IOS_DEVICE_ID" "$bundle_id" > /dev/null 2>&1 || true
  kill -9 "$app_pid" 2>/dev/null || true
  sleep 1
  if kill -0 "$app_pid" 2>/dev/null; then
    echo "Process $app_pid is still alive after kill!" >&2
    return 1
  fi

  echo "Phase 2: Re-launching app and resuming task..."
  xcrun simctl launch "$IOS_DEVICE_ID" "$bundle_id"

  local complete_json
  if ! complete_json=$(wait_for_event "resume_complete" 90 "$task_id"); then
    echo "Timed out waiting for 'resume_complete' after restarting iOS app. Events:" >&2
    curl -s "$SERVER_URL/callback_events" >&2
    echo "" >&2
    return 1
  fi

  local resume_pid status file_len
  resume_pid=$(json_field "$complete_json" "pid")
  status=$(json_field "$complete_json" "status")
  file_len=$(json_field "$complete_json" "fileLength")
  if [ "$status" != "complete" ] || [ -z "$resume_pid" ] || [ "$resume_pid" = "$app_pid" ]; then
    echo "Unexpected resume_complete payload on iOS: $complete_json" >&2
    return 1
  fi
  echo "SUCCESS (iOS): Paused appPid=$app_pid, killed, restarted resumePid=$resume_pid, completed size=$file_len!"
}

run_android_killed_resume_test() {
  echo ""
  echo "=== Running Android Emulator Killed-App Pause -> Kill -> Start -> Resume E2E Test ==="
  local pkg="com.bbflight.background_downloader_example"
  if [ -z "$ANDROID_DEVICE_ID" ]; then
    ANDROID_DEVICE_ID=$(adb devices | awk 'NR>1 && $2=="device" {print $1; exit}')
  fi
  if [ -z "$ANDROID_DEVICE_ID" ]; then
    echo "No booted Android device/emulator found." >&2
    return 1
  fi
  echo "Using Android device: $ANDROID_DEVICE_ID"

  local driver_target="integration_test/killed_app_resume_driver.dart"
  clear_events
  echo "Building Android debug APK with $driver_target..."
  flutter build apk --debug -t "$driver_target"

  local apk_path="$EXAMPLE_DIR/build/app/outputs/flutter-apk/app-debug.apk"
  if [ ! -f "$apk_path" ]; then
    echo "Built APK not found at $apk_path" >&2
    return 1
  fi

  adb -s "$ANDROID_DEVICE_ID" shell am force-stop "$pkg" || true
  adb -s "$ANDROID_DEVICE_ID" uninstall "$pkg" > /dev/null 2>&1 || true
  adb -s "$ANDROID_DEVICE_ID" install -r "$apk_path"
  adb -s "$ANDROID_DEVICE_ID" shell dumpsys deviceidle whitelist "+$pkg" > /dev/null 2>&1 || true
  echo "Phase 1: Launching MainActivity to start and pause download..."
  adb -s "$ANDROID_DEVICE_ID" shell am start -n "$pkg/.example.MainActivity"

  local paused_json
  if ! paused_json=$(wait_for_event "paused" 60); then
    echo "Timed out waiting for 'paused' event on Android. Events:" >&2
    curl -s "$SERVER_URL/callback_events" >&2
    echo "" >&2
    return 1
  fi
  local app_pid task_id
  app_pid=$(json_field "$paused_json" "pid")
  task_id=$(json_field "$paused_json" "taskId")
  echo "Paused taskId=$task_id in appPid=$app_pid; killing app process..."

  adb -s "$ANDROID_DEVICE_ID" shell am force-stop "$pkg" || true
  sleep 1
  local remaining_pid
  remaining_pid=$(adb -s "$ANDROID_DEVICE_ID" shell pidof "$pkg" | tr -d '\r' || true)
  if [ -n "$remaining_pid" ]; then
    echo "Process $remaining_pid still alive after force-stop!" >&2
    return 1
  fi

  echo "Phase 2: Re-launching MainActivity and resuming task..."
  adb -s "$ANDROID_DEVICE_ID" shell am start -n "$pkg/.example.MainActivity"

  local complete_json
  if ! complete_json=$(wait_for_event "resume_complete" 90 "$task_id"); then
    echo "Timed out waiting for 'resume_complete' after restarting Android app. Events:" >&2
    curl -s "$SERVER_URL/callback_events" >&2
    echo "" >&2
    return 1
  fi

  local resume_pid status file_len
  resume_pid=$(json_field "$complete_json" "pid")
  status=$(json_field "$complete_json" "status")
  file_len=$(json_field "$complete_json" "fileLength")
  if [ "$status" != "complete" ] || [ -z "$resume_pid" ] || [ "$resume_pid" = "$app_pid" ]; then
    echo "Unexpected resume_complete payload on Android: $complete_json" >&2
    return 1
  fi
  echo "SUCCESS (Android): Paused appPid=$app_pid, killed, restarted resumePid=$resume_pid, completed size=$file_len!"
}

if [ "$RUN_IOS" = true ]; then
  if [ "$RESUME_MODE" = true ]; then
    run_ios_killed_resume_test
  else
    run_ios_killed_test
  fi
fi

if [ "$RUN_ANDROID" = true ]; then
  if [ "$RESUME_MODE" = true ]; then
    run_android_killed_resume_test
  else
    run_android_killed_test
  fi
fi
