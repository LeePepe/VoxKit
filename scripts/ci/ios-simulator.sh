#!/usr/bin/env bash
set -euo pipefail
if ! command -v xcodebuild >/dev/null 2>&1; then echo "[ios] xcodebuild unavailable" >&2; exit 1; fi
destination="${VOXKIT_IOS_DESTINATION:-}"
if [[ "$destination" =~ ^[0-9A-Fa-f-]{36}$ ]]; then
  destination="platform=iOS Simulator,id=$destination"
else
  udid="$(xcrun simctl list devices available -j | python3 -c '
import json, re, sys
devices = json.load(sys.stdin).get("devices", {})
runtimes = sorted((k for k in devices if "iOS" in k), reverse=True)
match = re.search(r"OS=([0-9]+(?:\.[0-9]+)*)", sys.argv[1])
preferred = (match.group(1).replace(".", "-"),) if match else ()
name_match = re.search(r"name=([^,]+)", sys.argv[1])
preferred_name = name_match.group(1).strip() if name_match else "iPhone 17"
ordered = [r for r in runtimes if any(p in r for p in preferred)] + [r for r in runtimes if not any(p in r for p in preferred)]
for runtime in ordered:
    for exact in (True, False):
        for device in devices[runtime]:
            name = device.get("name", "")
            if device.get("isAvailable", True) and (name == preferred_name if exact else name.startswith("iPhone")):
                print(device["udid"]); raise SystemExit
' "$destination")"
  if [[ -n "$udid" ]]; then
    destination="platform=iOS Simulator,id=$udid"
  fi
fi
echo "[ios] destination: $destination"
derived_data_dir=""
cleanup() {
  if [[ -n "$derived_data_dir" && -d "$derived_data_dir" ]]; then
    rm -rf "$derived_data_dir"
  fi
}
trap cleanup EXIT
derived_data_args=()
if [[ -n "${VOXKIT_DERIVED_DATA_PATH:-}" ]]; then
  derived_data_args=(-derivedDataPath "$VOXKIT_DERIVED_DATA_PATH")
elif [[ -n "${RUNNER_TEMP:-}" ]]; then
  derived_data_dir="$(mktemp -d "${RUNNER_TEMP%/}/voxkit-ios-dd.XXXXXX")"
  derived_data_args=(-derivedDataPath "$derived_data_dir")
fi
xcodebuild test -scheme VoxKit-Package -destination "$destination" \
  "${derived_data_args[@]}" \
  -only-testing:VoxCoreTests -only-testing:VoxRefineTests -only-testing:VoxLLMTests \
  -only-testing:VoxSpeechTests -only-testing:VoxSpeechWhisperKitTests \
  -only-testing:VoxWorkflowTests -only-testing:CanaryTests -only-testing:GoldenTraceTests \
  -skipMacroValidation CODE_SIGNING_ALLOWED=NO
