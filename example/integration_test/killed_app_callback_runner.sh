#!/bin/bash
set -euo pipefail

# End-to-end verification that pre/post-execution callbacks wake up the Dart VM
# and execute even after the app process has been killed (SIGKILL).
#
# Usage:
#   ./killed_app_callback_runner.sh --ios
#   ./killed_app_callback_runner.sh --android
#   ./killed_app_callback_runner.sh          # runs both iOS and Android

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXAMPLE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_DIR="$(cd "$EXAMPLE_DIR/.." && pwd)"
cd "$EXAMPLE_DIR"

RUN_IOS=false
RUN_ANDROID=false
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

  clear_events
  echo "Building iOS simulator app with killed_app_callback_driver.dart..."
  flutter build ios --simulator --debug -t integration_test/killed_app_callback_driver.dart

  local app_path="$EXAMPLE_DIR/build/ios/iphonesimulator/Runner.app"
  if [ ! -d "$app_path" ]; then
    echo "Built app not found at $app_path" >&2
    return 1
  fi

  xcrun simctl terminate "$IOS_DEVICE_ID" "$bundle_id" > /dev/null 2>&1 || true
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
  if ! finished_json=$(wait_for_event "onTaskFinished" 45 "$task_id"); then
    echo "Timed out waiting for 'onTaskFinished' after killing iOS app. Events so far:" >&2
    curl -s "$SERVER_URL/callback_events" >&2
    echo "" >&2
    return 1
  fi

  local callback_pid status code finished_task_id
  callback_pid=$(json_field "$finished_json" "pid")
  status=$(json_field "$finished_json" "status")
  code=$(json_field "$finished_json" "responseStatusCode")
  finished_task_id=$(json_field "$finished_json" "taskId")
  echo "Received onTaskFinished: taskId=$finished_task_id status=$status code=$code callbackPid=$callback_pid (appPid=$app_pid)"

  if [ "$finished_task_id" != "$task_id" ] || [ "$status" != "complete" ] || [ "$code" != "200" ]; then
    echo "Unexpected onTaskFinished payload on iOS: $finished_json" >&2
    return 1
  fi
  if [ "$callback_pid" = "$app_pid" ] || [ -z "$callback_pid" ]; then
    echo "Expected callback to run in a new headless process pid != $app_pid, got $callback_pid" >&2
    return 1
  fi
  echo "SUCCESS (iOS): Killed appPid=$app_pid, headless callbackPid=$callback_pid executed onTaskFinished!"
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

  clear_events
  echo "Building Android debug APK with killed_app_callback_driver.dart..."
  flutter build apk --debug -t integration_test/killed_app_callback_driver.dart

  local apk_path="$EXAMPLE_DIR/build/app/outputs/flutter-apk/app-debug.apk"
  if [ ! -f "$apk_path" ]; then
    echo "Built APK not found at $apk_path" >&2
    return 1
  fi

  adb -s "$ANDROID_DEVICE_ID" shell am force-stop "$pkg" || true
  adb -s "$ANDROID_DEVICE_ID" install -r "$apk_path"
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
  if ! finished_json=$(wait_for_event "onTaskFinished" 90 "$task_id"); then
    echo "Timed out waiting for 'onTaskFinished' after killing Android app. Events:" >&2
    curl -s "$SERVER_URL/callback_events" >&2
    echo "" >&2
    adb -s "$ANDROID_DEVICE_ID" shell dumpsys jobscheduler | grep -A 20 "$pkg" | head -n 40 >&2 || true
    return 1
  fi

  local callback_pid status code finished_task_id
  callback_pid=$(json_field "$finished_json" "pid")
  status=$(json_field "$finished_json" "status")
  code=$(json_field "$finished_json" "responseStatusCode")
  finished_task_id=$(json_field "$finished_json" "taskId")
  echo "Received onTaskFinished: taskId=$finished_task_id status=$status code=$code callbackPid=$callback_pid (appPid=$app_pid)"

  if [ "$finished_task_id" != "$task_id" ] || [ "$status" != "complete" ] || [ "$code" != "200" ]; then
    echo "Unexpected onTaskFinished payload on Android: $finished_json" >&2
    return 1
  fi
  if [ "$callback_pid" = "$app_pid" ] || [ -z "$callback_pid" ]; then
    echo "Expected callback to run in a new headless process pid != $app_pid, got $callback_pid" >&2
    return 1
  fi
  echo "SUCCESS (Android): Killed appPid=$app_pid, headless callbackPid=$callback_pid executed onTaskFinished!"
}

if [ "$RUN_IOS" = true ]; then
  run_ios_killed_test
fi

if [ "$RUN_ANDROID" = true ]; then
  run_android_killed_test
fi
