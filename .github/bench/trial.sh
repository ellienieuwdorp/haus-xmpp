#!/usr/bin/env bash
# One benchmark trial on a fresh hosted runner. TRIAL is a JSON object from plan.json:
#   mode     stock     one `xcodebuild test`, as in apps.yml
#            split     build-for-testing, boot, test-without-building
#            overlap   boots while build-for-testing runs, then test-without-building
#            products  boot and test-without-building, from the products the build job uploaded
#            restored  products, on a device whose data was booted once, archived and unpacked again
#            build     only builds: compares index store, compilation cache and incremental cases
#            packages  every package's tests, one after another in one shared scratch folder
#   slim     none | native (simctl boot --disabledJob) | simslim (the pinned release)
#   device   a device type to create instead of the first iPhone on the runtime
set -euo pipefail

here=.github/bench
out="$RUNNER_TEMP/bench"
mkdir -p "$out"
bench() { python3 -I "$here/bench.py" "$@"; }
mark() { python3 -I -c 'import sys,time; print(f"{time.time():.3f}", sys.argv[1])' "$1" >> "$out/marks"; echo "== $1"; }
field() { python3 -I -c 'import json,os,sys; print(json.loads(os.environ["TRIAL"]).get(sys.argv[1], sys.argv[2]))' "$1" "$2"; }

mode=$(field mode stock)
slim=$(field slim none)
device=$(field device "")
project=(-project HausXMPP.xcodeproj -scheme HausXMPPLifecycle -derivedDataPath build/DerivedData)

mark setup
echo "$TRIAL on $ImageVersion"
sw_vers; xcodebuild -version; sysctl hw.memsize hw.ncpu
df -h / | tail -1

# The first iPhone on the newest iOS runtime the pinned Xcode supports, as apps.yml picks it.
pick() {
  local sdk; sdk=$(xcrun --sdk iphonesimulator --show-sdk-version)
  xcrun simctl list devices available --json | SDK="$sdk" python3 -I -c '
import itertools, json, os, sys
devices = json.load(sys.stdin)["devices"]
sdk = [int(part) for part in os.environ["SDK"].split(".")]
version = lambda key: [int(part) for part in itertools.takewhile(str.isdigit, key.rsplit(".iOS-", 1)[1].split("-"))]
runtimes = [key for key in devices if ".iOS-" in key and version(key) <= sdk]
for runtime in sorted(runtimes, key=version, reverse=True):
    phones = [device for device in devices[runtime] if device["name"].startswith("iPhone") and device["name"] != "iPhone Duo"]
    if phones:
        print(phones[0]["udid"], runtime, phones[0]["name"])
        break
'
}

boot() {
  local flags=() job
  case "$slim" in
    none) ;;
    native)
      while read -r job; do flags+=("--disabledJob=$job"); done < "$here/disabled-jobs.txt" ;;
    simslim)
      SIMSLIM_BOOT_TIMEOUT=8m "$RUNNER_TEMP/simslim" on "$UDID" --profile "$here/simslim-profile.json"
      "$RUNNER_TEMP/simslim" verify "$UDID" --profile "$here/simslim-profile.json"
      return ;;
  esac
  xcrun simctl boot "$UDID" ${flags[@]+"${flags[@]}"}
  xcrun simctl bootstatus "$UDID" -d | tail -4
}

build() { bench run "$out" build xcodebuild build-for-testing "${project[@]}" -destination "platform=iOS Simulator,id=$UDID" "$@"; }

run_tests() {
  local plans=(build/DerivedData/Build/Products/HausXMPPLifecycle_*.xctestrun)
  [[ ${#plans[@]} == 1 && -f "${plans[0]}" ]] || { echo "::error::Expected one compiled test plan"; exit 1; }
  bench run "$out" test xcodebuild test-without-building -xctestrun "${plans[0]}" \
    -destination "platform=iOS Simulator,id=$UDID" -resultBundlePath "$out/lifecycle.xcresult" -parallel-testing-enabled NO
}

bench sample "$out" &
sampler=$!
finish() {
  local status=$?
  mark report
  kill -TERM "$sampler" 2>/dev/null || true
  wait "$sampler" || true
  bench report "$out" || true
  mark end
  exit "$status"
}
trap finish EXIT

if [[ "$mode" != packages ]]; then
  chosen=$(pick)
  UDID=${chosen%% *}
  if [[ -n "$device" ]]; then
    runtime=$(cut -d' ' -f2 <<< "$chosen")
    UDID=$(xcrun simctl create bench "$device" "$runtime")
  fi
  test -n "$UDID"
  echo "Simulator: $chosen, using $UDID ${device:-}"
fi
if [[ "$slim" == simslim ]]; then
  archive="$RUNNER_TEMP/simslim.tar.gz"
  curl -fsSL --retry 2 --retry-all-errors --connect-timeout 10 --max-time 30 -o "$archive" \
    "https://github.com/MobAI-App/simslim/releases/download/v0.18.0/simslim-v0.18.0-macos-arm64.tar.gz"
  echo "d161ce938945239bbaaea767969c56235cff4ed7605c0d60324a2646263c0020  $archive" | shasum -a 256 -c -
  tar -xzf "$archive" -C "$RUNNER_TEMP" simslim
fi

case "$mode" in
  stock)
    mark build-and-test
    bench run "$out" test xcodebuild test "${project[@]}" -destination "platform=iOS Simulator,id=$UDID" \
      -resultBundlePath "$out/lifecycle.xcresult" -parallel-testing-enabled NO
    ;;
  split)
    mark build; build
    mark boot; boot
    mark test; run_tests
    ;;
  overlap)
    mark build
    boot > "$out/boot.txt" 2>&1 &
    booting=$!
    build
    mark boot-rest; wait "$booting"; cat "$out/boot.txt"
    mark test; run_tests
    ;;
  products)
    mark boot; boot
    mark test; run_tests
    ;;
  restored)
    data="$HOME/Library/Developer/CoreSimulator/Devices/$UDID/data"
    mark first-boot; boot
    mark settle; sleep 60
    mark shutdown; xcrun simctl shutdown "$UDID"
    mark archive
    du -sh "$data"
    tar -C "$data" --use-compress-program "zstd -T0 -3" -cf "$RUNNER_TEMP/device.tar.zst" .
    ls -lh "$RUNNER_TEMP/device.tar.zst"
    rm -rf "$data"; mkdir "$data"
    mark unpack; tar -C "$data" --use-compress-program "zstd -d -T0" -xpf "$RUNNER_TEMP/device.tar.zst"
    mark boot; boot
    mark test; run_tests
    ;;
  build)
    export NSUnbufferedIO=YES
    cache=(COMPILATION_CACHE_ENABLE_CACHING=YES "COMPILATION_CACHE_CAS_PATH=$RUNNER_TEMP/cas")
    fresh() { rm -rf build/DerivedData; mark "$1"; shift; build "$@"; }
    fresh plain-1
    fresh no-index COMPILER_INDEX_STORE_ENABLE=NO
    fresh cache-cold COMPILER_INDEX_STORE_ENABLE=NO "${cache[@]}"
    mark size; du -sh "$RUNNER_TEMP/cas"
    fresh cache-warm COMPILER_INDEX_STORE_ENABLE=NO "${cache[@]}"
    echo 'private func benchmarkEdit() -> Int { 1 }' >> App/HausXMPPApp.swift
    fresh cache-app-edit COMPILER_INDEX_STORE_ENABLE=NO "${cache[@]}"
    printf 'func benchmarkEdit() -> Int { 1 }\n' > Packages/XMPPProtocol/Sources/XMPPProtocol/BenchmarkEdit.swift
    fresh cache-base-package-edit COMPILER_INDEX_STORE_ENABLE=NO "${cache[@]}"
    git checkout -q -- App; rm Packages/XMPPProtocol/Sources/XMPPProtocol/BenchmarkEdit.swift
    fresh plain-2
    ;;
  packages)
    for package in XMPPProtocol MessageStore OMEMOCrypto OMEMO MessagingCore MediaImport; do
      mark "$package"
      bench run "$out" "swift" swift test --package-path "Packages/$package" --scratch-path "$RUNNER_TEMP/spm" --parallel
      grep -E 'Build complete|Test run with|Executed [1-9]' "$out/swift.log" | tail -4
    done
    du -sh "$RUNNER_TEMP/spm"
    ;;
esac
