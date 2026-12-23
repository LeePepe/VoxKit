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
def runtime_version(key):
    m = re.search(r"iOS-([0-9]+(?:-[0-9]+)*)$", key)
    return tuple(int(part) for part in m.group(1).split("-")) if m else ()
runtimes = sorted((k for k in devices if "iOS-" in k), key=runtime_version, reverse=True)
requested_os = None
requested_os_raw = None
requested_name = None
for token in sys.argv[1].split(","):
    part = token.strip()
    if "=" not in part:
        continue
    key, value = (item.strip() for item in part.split("=", 1))
    if key == "OS":
        if not re.fullmatch(r"[0-9]+(?:\.[0-9]+)*", value):
            sys.stderr.write(f"[ios] invalid OS destination constraint: {value!r}\n")
            raise SystemExit(1)
        requested_os_raw = value
        requested_os = tuple(int(seg) for seg in value.split("."))
    elif key == "name":
        if not value:
            sys.stderr.write("[ios] empty name destination constraint\n")
            raise SystemExit(1)
        requested_name = value
candidate_runtimes = [r for r in runtimes if runtime_version(r) == requested_os] if requested_os else runtimes
if requested_os and not candidate_runtimes:
    sys.stderr.write(f"[ios] no available iOS simulator runtime matches OS={requested_os_raw}\n")
    raise SystemExit(1)
if requested_name:
    for runtime in candidate_runtimes:
        for device in devices[runtime]:
            if device.get("isAvailable", True) and device.get("name", "") == requested_name:
                print(device["udid"]); raise SystemExit
    sys.stderr.write(f"[ios] no available iOS simulator matches name={requested_name}\n")
    raise SystemExit(1)
for runtime in candidate_runtimes:
    for exact in (True, False):
        for device in devices[runtime]:
            name = device.get("name", "")
            if device.get("isAvailable", True) and (name == "iPhone 17" if exact else name.startswith("iPhone")):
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
set -- xcodebuild test -scheme VoxKit-Package -destination "$destination"
if [[ -n "${VOXKIT_DERIVED_DATA_PATH:-}" ]]; then
  set -- "$@" -derivedDataPath "$VOXKIT_DERIVED_DATA_PATH"
elif [[ -n "${RUNNER_TEMP:-}" ]]; then
  derived_data_dir="$(mktemp -d "${RUNNER_TEMP%/}/voxkit-ios-dd.XXXXXX")"
  set -- "$@" -derivedDataPath "$derived_data_dir"
fi
set -- "$@" \
  -only-testing:VoxCoreTests -only-testing:VoxRefineTests -only-testing:VoxLLMTests \
  -only-testing:VoxSpeechTests -only-testing:VoxSpeechWhisperKitTests \
  -only-testing:VoxWorkflowTests -only-testing:CanaryTests -only-testing:GoldenTraceTests \
  -skipMacroValidation CODE_SIGNING_ALLOWED=NO
if command -v ci-heavy-lock >/dev/null 2>&1; then
  ci-heavy-lock --pool sim --slots 1 -- "$@"
else
  "$@"
fi
