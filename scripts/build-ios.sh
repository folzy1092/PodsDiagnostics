#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
mode="${1:-all}"
if [[ "$mode" != all && "$mode" != test && "$mode" != ipa ]]; then
  echo 'Usage: scripts/build-ios.sh [all|test|ipa]' >&2
  exit 2
fi
root="$PWD"
build="$root/.build-ci"
out="$root/.build-release"
mkdir -p "$build" "$out"
command -v xcodegen >/dev/null
generator="$(xcodegen --version)"
if [[ "${CI:-}" == true || "${GITHUB_ACTIONS:-}" == true ]]; then
  grep -Eq '(^|[[:space:]])2\.45\.0$' <<<"$generator"
fi
xcodebuild -version | tee "$out/toolchain.txt"
printf 'XcodeGen %s\n' "$generator" | tee -a "$out/toolchain.txt"
printf 'iPhoneOS SDK %s\n' "$(xcrun --sdk iphoneos --show-sdk-version)" | tee -a "$out/toolchain.txt"
xcodegen generate --spec project.yml
common=(-project PodsDiagnostics.xcodeproj -scheme PodsDiagnostics CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=)
if [[ "$mode" != ipa ]]; then
  dest="$(xcrun simctl list devices available --json | python3 -c '
import json,re,sys
devices=json.load(sys.stdin)["devices"]
candidates=[]
for runtime, entries in devices.items():
    match=re.search(r"\.iOS-(\d+(?:-\d+)*)$", runtime)
    if not match: continue
    version=tuple(map(int,match[1].split("-")))
    for item in entries:
        name=item.get("name","")
        if item.get("isAvailable") and name.startswith("iPhone"):
            candidates.append((version,name=="iPhone 17",name,item["udid"]))
if not candidates: sys.exit("No available iPhone simulator")
print(max(candidates)[-1])')"
  rm -rf "$build/results.xcresult"
  xcodebuild "${common[@]}" -destination "id=$dest" -derivedDataPath "$build/simulator" \
    -parallel-testing-enabled NO -resultBundlePath "$build/results.xcresult" test
  xcrun xcresulttool get test-results summary --path "$build/results.xcresult" >"$out/tests.json"
fi
if [[ "$mode" != test ]]; then
  xcodebuild "${common[@]}" -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
    -derivedDataPath "$build/device" ARCHS=arm64 ONLY_ACTIVE_ARCH=NO build
  app="$build/device/Build/Products/Release-iphoneos/PodsDiagnostics.app"
  arch="$(lipo -archs "$app/PodsDiagnostics")"
  [[ "$arch" == arm64 ]] || { echo "Expected arm64, got $arch" >&2; exit 1; }
  xcrun vtool -show-build "$app/PodsDiagnostics" >"$out/platform.txt"
  grep -Eq '^[[:space:]]*platform[[:space:]]+IOS[[:space:]]*$' "$out/platform.txt"
  if codesign -dv "$app" >/dev/null 2>&1; then
    echo "Expected unsigned app" >&2
    exit 1
  fi
  stage="$(mktemp -d "$build/payload.XXXXXXXX")"
  trap 'rm -rf "$stage"' EXIT
  mkdir "$stage/Payload"
  ditto --norsrc "$app" "$stage/Payload/PodsDiagnostics.app"
  rm -f "$out/PodsDiagnostics.ipa"
  (cd "$stage" && /usr/bin/zip -X -q -r "$out/PodsDiagnostics.ipa" Payload)
  python3 scripts/verify-ipa.py "$out/PodsDiagnostics.ipa"
  (cd "$out" && shasum -a 256 PodsDiagnostics.ipa | tee SHA256SUMS)
fi
git rev-parse HEAD >"$out/source.txt"
