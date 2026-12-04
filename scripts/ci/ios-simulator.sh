#!/usr/bin/env bash
set -euo pipefail
if ! command -v xcodebuild >/dev/null 2>&1; then echo "[ios] xcodebuild unavailable" >&2; exit 1; fi
destination="${VOXKIT_IOS_DESTINATION:-}"
if [[ "$destination" =~ ^[0-9A-Fa-f-]{36}$ ]]; then
  destination="platform=iOS Simulator,id=$destination"
else
  udid="$(xcrun simctl list devices available -j | python3 -c '
import json, sys
devices = json.load(sys.stdin).get("devices", {})
runtimes = sorted((k for k in devices if "iOS" in k), reverse=True)
preferred = ("26-2",) if "OS=26.2" in sys.argv[1] else ()
ordered = [r for r in runtimes if any(p in r for p in preferred)] + [r for r in runtimes if not any(p in r for p in preferred)]
for runtime in ordered:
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
xcodebuild test -scheme VoxKit-Package -destination "$destination" \
  -only-testing:VoxCoreTests -only-testing:VoxRefineTests -only-testing:VoxLLMTests \
  -only-testing:VoxSpeechTests -only-testing:VoxSpeechWhisperKitTests \
  -only-testing:VoxWorkflowTests -only-testing:CanaryTests -only-testing:GoldenTraceTests \
  -skipMacroValidation CODE_SIGNING_ALLOWED=NO
