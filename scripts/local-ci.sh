#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ./scripts/local-ci.sh [options]

Local platform targets (defaults to --all when invoked with no options,
or --apple + --android when --cloud/--remote is passed without explicit platform flags):
  --windows          Run Windows xUnit tests (plus WPF build when on Windows)
  --android          Run Android unit tests & Debug APK build
  --apple            Run Apple Mac Catalyst build & iOS Simulator unit tests
  --all              Run all local targets (Windows, Android, Apple)

Options:
  --catalyst-debug   Build Mac Catalyst in Debug instead of Release
  --cloud, --remote  Dispatch GitHub Actions ci.yml (Windows-only by default; run_android=false, include_apple=false)
                     in parallel with local checks and wait for completion
  --ref <branch>     Git ref to use for --cloud workflow dispatch (default: current branch)
  --no-watch         With --cloud, dispatch ci.yml without waiting for completion
  --verbose          Stream full xcodebuild output to stdout in addition to log files
  -h, --help         Show this help
EOF
}

START_EPOCH="$(date +%s)"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

RUN_WINDOWS=0
RUN_ANDROID=0
RUN_APPLE=0
PLATFORM_FLAG_SET=0

CATALYST_CONFIG="Release"
USE_CLOUD=0
CLOUD_REF=""
WATCH_CLOUD=1
VERBOSE=0

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --windows)
      RUN_WINDOWS=1
      PLATFORM_FLAG_SET=1
      ;;
    --android)
      RUN_ANDROID=1
      PLATFORM_FLAG_SET=1
      ;;
    --apple)
      RUN_APPLE=1
      PLATFORM_FLAG_SET=1
      ;;
    --all)
      RUN_WINDOWS=1
      RUN_ANDROID=1
      RUN_APPLE=1
      PLATFORM_FLAG_SET=1
      ;;
    --catalyst-debug)
      CATALYST_CONFIG="Debug"
      ;;
    --cloud|--remote)
      USE_CLOUD=1
      ;;
    --ref)
      shift
      CLOUD_REF="${1:-}"
      if [[ -z "$CLOUD_REF" ]]; then
        echo "--ref requires a branch or tag name" >&2
        exit 1
      fi
      ;;
    --no-watch)
      WATCH_CLOUD=0
      ;;
    --verbose)
      VERBOSE=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
  shift
done

if [[ "$PLATFORM_FLAG_SET" -eq 0 ]]; then
  if [[ "$USE_CLOUD" -eq 1 ]]; then
    RUN_APPLE=1
    RUN_ANDROID=1
  else
    RUN_WINDOWS=1
    RUN_ANDROID=1
    RUN_APPLE=1
  fi
fi

detect_java_home() {
  if [[ -n "${JAVA_HOME:-}" && -x "${JAVA_HOME}/bin/java" ]]; then
    echo "$JAVA_HOME"
    return 0
  fi
  if [[ -x "/opt/homebrew/opt/openjdk@17/bin/java" ]]; then
    echo "/opt/homebrew/opt/openjdk@17"
    return 0
  fi
  local cellar_jdk
  cellar_jdk="$(find /opt/homebrew/Cellar/openjdk@17 -maxdepth 1 -mindepth 1 -type d 2>/dev/null | sort -V | tail -n1 || true)"
  if [[ -n "$cellar_jdk" && -x "$cellar_jdk/bin/java" ]]; then
    echo "$cellar_jdk"
    return 0
  fi
  /usr/libexec/java_home -v 17 2>/dev/null
}

detect_android_home() {
  if [[ -n "${ANDROID_HOME:-}" && -d "${ANDROID_HOME}" ]]; then
    echo "$ANDROID_HOME"
    return 0
  fi
  if [[ -n "${ANDROID_SDK_ROOT:-}" && -d "${ANDROID_SDK_ROOT}" ]]; then
    echo "$ANDROID_SDK_ROOT"
    return 0
  fi
  if [[ -d "$HOME/Library/Android/sdk" ]]; then
    echo "$HOME/Library/Android/sdk"
    return 0
  fi
  if [[ -d "$HOME/Android/Sdk" ]]; then
    echo "$HOME/Android/Sdk"
    return 0
  fi
  return 0
}

select_iphone_simulator() {
  python3 - <<'PY'
import json, subprocess, sys
data = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"]))
candidates = []
for runtime, devices in data.get("devices", {}).items():
    if "iOS" not in runtime:
        continue
    for d in devices:
        if d.get("isAvailable") and "iPhone" in d.get("name", ""):
            candidates.append((runtime, d.get("state") == "Booted", d["name"], d["udid"]))
if not candidates:
    sys.exit("No available iPhone simulator found")
candidates.sort(reverse=True)
chosen = candidates[0]
print(f"Selected simulator: {chosen[0]} / {chosen[2]} (booted={chosen[1]})", file=sys.stderr)
print(chosen[3])
PY
}

run_xcodebuild_logged() {
  local log_file="$1"
  shift
  if [[ "$VERBOSE" -eq 1 ]]; then
    xcodebuild "$@" 2>&1 | tee "$log_file"
  else
    xcodebuild "$@" >"$log_file" 2>&1
  fi
}

CI_RUN_ID=""
CI_RUN_URL=""

if [[ "$USE_CLOUD" -eq 1 ]]; then
  if [[ -z "$CLOUD_REF" ]]; then
    CLOUD_REF="$(git -C "$ROOT_DIR" rev-parse --abbrev-ref HEAD)"
  fi
  if [[ "$CLOUD_REF" == "HEAD" ]]; then
    echo "Detached HEAD detected; pass --ref <branch> when using --cloud." >&2
    exit 1
  fi

  if [[ -n "$(git -C "$ROOT_DIR" status --porcelain)" ]]; then
    echo "WARNING: Working tree has uncommitted changes; GitHub Actions ci.yml will test pushed '${CLOUD_REF}' while local checks test your working tree." >&2
  fi
  LOCAL_SHA="$(git -C "$ROOT_DIR" rev-parse HEAD 2>/dev/null || true)"
  REMOTE_SHA="$(git -C "$ROOT_DIR" rev-parse "origin/${CLOUD_REF}" 2>/dev/null || true)"
  if [[ -n "$LOCAL_SHA" && -n "$REMOTE_SHA" && "$LOCAL_SHA" != "$REMOTE_SHA" ]]; then
    echo "WARNING: Local HEAD (${LOCAL_SHA:0:7}) differs from origin/${CLOUD_REF} (${REMOTE_SHA:0:7}); push first if you want cloud CI to test local commits." >&2
  fi

  CLOUD_ANDROID="true"
  if [[ "$RUN_ANDROID" -eq 1 ]]; then
    CLOUD_ANDROID="false"
  fi
  CLOUD_WINDOWS="true"
  if [[ "$RUN_WINDOWS" -eq 1 ]]; then
    case "$(uname -s)" in
      MINGW*|MSYS*|CYGWIN*|Windows_NT)
        CLOUD_WINDOWS="false"
        ;;
    esac
  fi

  REPO_SLUG="$(cd "$ROOT_DIR" && gh repo view --json nameWithOwner -q .nameWithOwner)"
  PREV_LATEST_RUN_ID="$(gh run list -R "$REPO_SLUG" --workflow=ci.yml --limit 1 --json databaseId -q '.[0].databaseId // ""' || true)"
  DISPATCH_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  echo "==> [GitHub Actions] Dispatching ci.yml on '${CLOUD_REF}' in parallel (run_android=${CLOUD_ANDROID}, run_windows=${CLOUD_WINDOWS}, include_apple=false)..."
  (
    cd "$ROOT_DIR"
    gh workflow run ci.yml --ref "$CLOUD_REF" \
      -f run_android="$CLOUD_ANDROID" \
      -f run_windows="$CLOUD_WINDOWS" \
      -f include_apple=false
  )

  for _ in 1 2 3 4 5; do
    CANDIDATE_ID="$(gh run list -R "$REPO_SLUG" --workflow=ci.yml --limit 5 --json databaseId,event,createdAt --jq ".[] | select(.event==\"workflow_dispatch\" and .createdAt >= \"${DISPATCH_UTC}\") | .databaseId" | head -n1 || true)"
    if [[ -n "$CANDIDATE_ID" && "$CANDIDATE_ID" != "$PREV_LATEST_RUN_ID" ]]; then
      CI_RUN_ID="$CANDIDATE_ID"
      CI_RUN_URL="https://github.com/${REPO_SLUG}/actions/runs/${CI_RUN_ID}"
      echo "==> [GitHub Actions] Running in parallel: ${CI_RUN_URL}"
      break
    fi
    sleep 3
  done
  if [[ -z "$CI_RUN_ID" ]]; then
    echo "==> [GitHub Actions] ci.yml dispatched (run ID pending; check Actions tab if not captured)."
  fi
fi

on_local_failure() {
  if [[ -n "$CI_RUN_URL" ]]; then
    echo "==> Local CI failed. Dispatched GitHub Actions run is at: ${CI_RUN_URL}" >&2
  fi
}
trap on_local_failure ERR

if [[ "$RUN_WINDOWS" -eq 1 ]]; then
  echo "==> [Windows] Running xUnit tests..."
  (
    cd "$ROOT_DIR/MusicoWindows"
    dotnet test MusicoWindows.Tests/MusicoWindows.Tests.csproj -c Release
    case "$(uname -s)" in
      MINGW*|MSYS*|CYGWIN*|Windows_NT)
        dotnet build MusicoWindows/MusicoWindows.csproj -c Release --no-restore
        ;;
      *)
        echo "==> [Windows] Skipping WPF EXE build on $(uname -s) (Microsoft.NET.Sdk.WindowsDesktop runs on Windows / ci.yml)."
        ;;
    esac
  )
fi

if [[ "$RUN_ANDROID" -eq 1 ]]; then
  echo "==> [Android] Running unit tests & Debug APK build..."
  JAVA_17="$(detect_java_home)"
  ANDROID_SDK_DIR="$(detect_android_home)"
  (
    cd "$ROOT_DIR/MusicoAndroid"
    export JAVA_HOME="$JAVA_17"
    if [[ -n "$ANDROID_SDK_DIR" ]]; then
      export ANDROID_HOME="$ANDROID_SDK_DIR"
    fi
    chmod +x gradlew
    ./gradlew testDebugUnitTest assembleDebug --stacktrace
  )
fi

if [[ "$RUN_APPLE" -eq 1 ]]; then
  echo "==> [Apple] Step 1/2: Building Mac Catalyst (${CATALYST_CONFIG}, arm64, unsigned)..."
  mkdir -p "$ROOT_DIR/Musico/build"
  (
    cd "$ROOT_DIR/Musico"
    CATALYST_LOG="build/ci-catalyst.log"
    if ! run_xcodebuild_logged "$CATALYST_LOG" \
      -project Musico.xcodeproj -scheme Musico \
      -configuration "$CATALYST_CONFIG" \
      -destination 'generic/platform=macOS,variant=Mac Catalyst' \
      -derivedDataPath build/DerivedData \
      ARCHS=arm64 \
      ONLY_ACTIVE_ARCH=YES \
      CODE_SIGNING_ALLOWED=NO \
      build; then
      echo "==> [Apple] Mac Catalyst build failed! Log tail (${CATALYST_LOG}):" >&2
      grep -E "error:|fatal error:|\*\* BUILD FAILED \*\*" "$CATALYST_LOG" | tail -n 30 >&2 || true
      tail -n 40 "$CATALYST_LOG" >&2 || true
      exit 1
    fi
    grep -E "\*\* BUILD SUCCEEDED \*\*" "$CATALYST_LOG" || echo "==> [Apple] Mac Catalyst build succeeded."
  )

  echo "==> [Apple] Step 2/2: Building & running iOS Simulator unit tests..."
  SIM_UDID="$(select_iphone_simulator)"
  (
    cd "$ROOT_DIR/Musico"
    IOS_BUILD_LOG="build/ci-ios-build.log"
    IOS_TEST_LOG="build/ci-ios-test.log"

    (xcrun simctl boot "$SIM_UDID" >/dev/null 2>&1 || true) &
    if ! run_xcodebuild_logged "$IOS_BUILD_LOG" \
      -project Musico.xcodeproj -scheme Musico \
      -destination "platform=iOS Simulator,id=$SIM_UDID" \
      -derivedDataPath build/DerivedData \
      ONLY_ACTIVE_ARCH=YES \
      CODE_SIGNING_ALLOWED=NO \
      build-for-testing; then
      echo "==> [Apple] iOS build-for-testing failed! Log tail (${IOS_BUILD_LOG}):" >&2
      grep -E "error:|fatal error:|\*\* TEST BUILD FAILED \*\*|\*\* BUILD FAILED \*\*" "$IOS_BUILD_LOG" | tail -n 30 >&2 || true
      tail -n 40 "$IOS_BUILD_LOG" >&2 || true
      exit 1
    fi

    TEST_PASSED=0
    for attempt in 1 2 3; do
      xcrun simctl boot "$SIM_UDID" >/dev/null 2>&1 || true
      xcrun simctl bootstatus "$SIM_UDID" -b
      if run_xcodebuild_logged "$IOS_TEST_LOG" \
        -project Musico.xcodeproj -scheme Musico \
        -destination "platform=iOS Simulator,id=$SIM_UDID" \
        -derivedDataPath build/DerivedData \
        -retry-tests-on-failure \
        -test-iterations 2 \
        CODE_SIGNING_ALLOWED=NO \
        test-without-building; then
        TEST_PASSED=1
        break
      fi
      if ! grep -Eq "failed preflight checks|RPC timeout|Early unexpected exit|XPC connection interrupted|Lost connection to the test manager" "$IOS_TEST_LOG"; then
        break
      fi
      echo "==> [Apple] Transient simulator error on attempt ${attempt}/3; rebooting simulator and retrying..." >&2
      xcrun simctl shutdown "$SIM_UDID" >/dev/null 2>&1 || true
      sleep 8
    done

    if [[ "$TEST_PASSED" -ne 1 ]]; then
      echo "==> [Apple] iOS Simulator tests failed! Log tail (${IOS_TEST_LOG}):" >&2
      grep -E "error:|failed|Executed [0-9]+ tests|\*\* TEST .*FAILED \*\*" "$IOS_TEST_LOG" | grep -v "^Test Suite" | tail -n 40 >&2 || true
      tail -n 40 "$IOS_TEST_LOG" >&2 || true
      exit 1
    fi
    grep -E "Executed [0-9]+ tests|\*\* TEST .*SUCCEEDED \*\*" "$IOS_TEST_LOG" | tail -n 10 || true
  )
fi

trap - ERR

if [[ "$USE_CLOUD" -eq 1 && "$WATCH_CLOUD" -eq 1 ]]; then
  if [[ -z "$CI_RUN_ID" ]]; then
    echo "==> [GitHub Actions] Warning: Could not capture dispatched run ID; skipping watch." >&2
  else
    echo "==> [GitHub Actions] Waiting for run ${CI_RUN_ID} to finish (${CI_RUN_URL})..."
    while true; do
      RUN_JSON="$(cd "$ROOT_DIR" && gh run view "$CI_RUN_ID" --json status,conclusion,jobs 2>/dev/null || true)"
      if [[ -n "$RUN_JSON" ]]; then
        STATUS="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("status",""))' "$RUN_JSON" 2>/dev/null || true)"
        CONCLUSION="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("conclusion",""))' "$RUN_JSON" 2>/dev/null || true)"
        if [[ "$STATUS" == "completed" ]]; then
          echo "==> [GitHub Actions] Run ${CI_RUN_ID} completed with conclusion=${CONCLUSION}."
          python3 - "$RUN_JSON" <<'PY'
import json, sys
jobs = json.loads(sys.argv[1]).get("jobs", [])
for j in jobs:
    print(f"    - {j.get('name')}: {j.get('conclusion')}")
PY
          if [[ "$CONCLUSION" != "success" ]]; then
            echo "Cloud CI failed! Inspect: gh run view ${CI_RUN_ID}" >&2
            exit 1
          fi
          break
        fi
      fi
      sleep 10
    done
  fi
fi

END_EPOCH="$(date +%s)"
ELAPSED="$((END_EPOCH - START_EPOCH))"
echo "==> Local CI completed successfully in ${ELAPSED}s."
