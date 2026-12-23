#!/usr/bin/env bash
# One benchmark job on a fresh hosted runner. TRIAL is a JSON object from plan.json:
#   mode  stock     one `xcodebuild test`, as in apps.yml; `boot` can be fewer, which switches services off beforehand, or
#                   early, which also boots the simulator while the build runs; `index` no leaves out the index
#                   store; `cache` yes compiles through a cache kept between jobs, after an `edit` to app or base code;
#                   `plain` yes leaves out all monitoring and prints as little as apps.yml does
#         series    one build-for-testing, then each of `arms` on a simulator of its own, in the order given
#         build     only builds: compares index store, compilation cache and incremental cases
#         apps      the iOS device build and the Mac tests, as in apps.yml; takes `index`, `cache` and `edit` too
#         packages  every package's tests, one after another in one shared scratch folder
#   arms  none | fewer (services switched off in launchd_sim's own store) | simslim (the pinned release) | restored
#         (booted once, archived and unpacked again), each optionally with a device type after a colon
set -euo pipefail

here=.github/bench
root="$RUNNER_TEMP/bench"
out="$root"
mkdir -p "$out"
bench() { python3 -I "$here/bench.py" "$@"; }
mark() { python3 -I -c 'import sys,time; print(f"{time.time():.3f}", sys.argv[1])' "$1" >> "$out/marks"; echo "== $1"; }
field() { python3 -I -c 'import json,os,sys; print(json.loads(os.environ["TRIAL"]).get(sys.argv[1], sys.argv[2]))' "$1" "$2"; }

mode=$(field mode stock)
export BENCH_DEADLINE=720
[[ "$mode" != stock ]] || BENCH_DEADLINE=1500
slim=none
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

# launchd_sim reads this store when it starts, however the simulator is booted. `simctl boot --disabledJob` is
# accepted but switches nothing off.
switch_off() {
  python3 -I -c '
import os, plistlib, sys
store = f"/private/var/tmp/com.apple.CoreSimulator.SimDevice.{sys.argv[1]}"
os.makedirs(store, mode=0o700, exist_ok=True)
with open(f"{store}/disabled.plist", "wb") as file:
    plistlib.dump({label: True for label in open(sys.argv[2]).read().split()}, file)
' "$UDID" "$here/disabled-jobs.txt"
}

running_services() {
  bench limit 90 xcrun simctl spawn "$UDID" launchctl list > "$out/services.txt" || return 0
  echo "SERVICES $(awk '$1 != "-"' "$out/services.txt" | wc -l) running, on the switch-off list:" \
    "$(awk '$1 != "-" { print $3 }' "$out/services.txt" | grep -cFxf "$here/disabled-jobs.txt" || true)"
}

boot() {
  case "$slim" in
    none) ;;
    fewer) switch_off ;;
    simslim)
      SIMSLIM_BOOT_TIMEOUT=8m "$RUNNER_TEMP/simslim" on "$UDID" --profile "$here/simslim-profile.json"
      "$RUNNER_TEMP/simslim" verify "$UDID" --profile "$here/simslim-profile.json"
      return ;;
    restored)
      local data="$HOME/Library/Developer/CoreSimulator/Devices/$UDID/data" archive="$RUNNER_TEMP/device.tar.zst"
      slim=none
      mark first-boot; boot
      mark settle; sleep 45
      mark shutdown; xcrun simctl shutdown "$UDID"
      mark archive; du -sh "$data"
      tar -C "$data" --use-compress-program "zstd -T0 -3" -cf "$archive" .
      ls -lh "$archive"
      rm -rf "$data"; mkdir "$data"
      mark unpack; tar -C "$data" --use-compress-program "zstd -d -T0" -xpf "$archive"
      rm "$archive"
      mark boot ;;
  esac
  bench limit 240 xcrun simctl boot "$UDID"
  [[ "${1:-}" != --no-wait ]] || return 0
  bench limit 480 xcrun simctl bootstatus "$UDID" -d
}

# A developer's Mac clones the unused simulator in BENCH_CLONE, under a name its clean-up knows.
new_device() {
  if [[ -n "${BENCH_CLONE:-}" ]]; then xcrun simctl clone "$BENCH_CLONE" "agent-bench-$1"
  else xcrun simctl create "bench-$1" "$2" "$runtime"; fi
}

edit() {
  case "$1" in
    app) echo 'private func benchmarkEdit() -> Int { 1 }' >> App/HausXMPPApp.swift ;;
    base) printf 'func benchmarkEdit() -> Int { 1 }\n' > Packages/XMPPProtocol/Sources/XMPPProtocol/BenchmarkEdit.swift ;;
  esac
}

# The extra build settings a trial asks for, and its source edit.
prepare_settings() {
  settings=()
  [[ "$(field index yes)" == yes ]] || settings+=(COMPILER_INDEX_STORE_ENABLE=NO)
  if [[ "$(field cache no)" == yes ]]; then
    settings+=("${cache[@]}")
    du -sh "$RUNNER_TEMP/cas" 2>/dev/null || echo "No compile cache to start from"
  fi
  edit "$(field edit none)"
}

cache=(COMPILATION_CACHE_ENABLE_CACHING=YES "COMPILATION_CACHE_CAS_PATH=$RUNNER_TEMP/cas")
build() { bench run "$out" build xcodebuild build-for-testing "${project[@]}" -destination "platform=iOS Simulator,id=$UDID" "$@"; }

run_tests() {
  local plans=(build/DerivedData/Build/Products/HausXMPPLifecycle_*.xctestrun)
  [[ ${#plans[@]} == 1 && -f "${plans[0]}" ]] || { echo "::error::Expected one compiled test plan"; exit 1; }
  bench run "$out" test xcodebuild test-without-building -xctestrun "${plans[0]}" \
    -destination "platform=iOS Simulator,id=$UDID" -resultBundlePath "$out/lifecycle.xcresult" -parallel-testing-enabled NO
}

# Not through `bench`: a background function runs in a subshell, which would take the signal instead of the sampler.
sampler=
start_sampler() { [[ "$plain" == no ]] || return 0; python3 -I "$here/bench.py" sample "$out" & sampler=$!; }
stop_sampler() {
  mark report
  if [[ -n "$sampler" ]]; then
    kill -TERM "$sampler" 2>/dev/null || true
    wait "$sampler" || true
  fi
  bench report "$out" || true
  mark end
}
finish() {
  local status=$?
  out="$root"
  stop_sampler
  [[ -z "$watchdog" ]] || kill "$watchdog" 2>/dev/null || true
  exit "$status"
}

# Ahead of the simulator's hundreds of processes, so the job can still report when they take the whole machine.
plain=$(field plain no)
if [[ -n "${GITHUB_ACTIONS:-}" && "$plain" == no ]]; then
  # pgrep leaves out its own ancestors, which these are, unless told otherwise.
  runner=$(pgrep -af 'Runner\.(Listener|Worker)' | tr '\n' ' ') || true
  # shellcheck disable=SC2086 # One argument per process.
  sudo -n renice -n -15 -p $runner || true
fi
watchdog=
if [[ "$plain" == no ]]; then
  python3 -I "$here/bench.py" watchdog "$RUNNER_TEMP/bench-child" $$ "${BENCH_LIMIT:-2100}" & watchdog=$!
fi
trap '[[ -z "$watchdog" ]] || kill "$watchdog" 2>/dev/null || true' EXIT

chosen=$(pick)
UDID=${chosen%% *}
runtime=$(cut -d' ' -f2 <<< "$chosen")
phone=$(cut -d' ' -f3- <<< "$chosen")
test -n "$UDID"
echo "Simulator: $chosen"

case "$mode" in
  stock)
    [[ -z "${BENCH_CLONE:-}" ]] || UDID=$(new_device stock "$phone")
    start_sampler; trap finish EXIT
    case "$(field boot none)" in
      none) ;;
      fewer) switch_off ;;
      early) slim=fewer; mark boot; boot --no-wait ;;
    esac
    prepare_settings
    mark build-and-test
    command=(xcodebuild test "${project[@]}" ${settings[@]+"${settings[@]}"} -destination "platform=iOS Simulator,id=$UDID"
      -resultBundlePath "$out/lifecycle.xcresult" -parallel-testing-enabled NO)
    if [[ "$plain" == no ]]; then
      bench run "$out" test "${command[@]}" || failed=$?
      running_services
    else
      "${command[@]}" -quiet 2>&1 | sed 's/^/0 /' > "$out/test.log" || failed=$?
      grep -E 'elapsed -- Testing started|error: ' "$out/test.log" | head -20 || true
    fi
    exit "${failed:-0}"
    ;;
  series)
    if [[ "$TRIAL" == *simslim* ]]; then
      archive="$RUNNER_TEMP/simslim.tar.gz"
      curl -fsSL --retry 2 --retry-all-errors --connect-timeout 10 --max-time 30 -o "$archive" \
        "https://github.com/MobAI-App/simslim/releases/download/v0.18.0/simslim-v0.18.0-macos-arm64.tar.gz"
      echo "d161ce938945239bbaaea767969c56235cff4ed7605c0d60324a2646263c0020  $archive" | shasum -a 256 -c -
      tar -xzf "$archive" -C "$RUNNER_TEMP" simslim
    fi
    mark build; build
    mark built
    failed=()
    position=0
    while IFS=: read -r -u 3 kind model; do
      position=$((position + 1))
      export ARM="$kind${model:+ on $model}" POSITION=$position
      out="$root/$position-$kind"
      mkdir -p "$out"
      echo "::group::$position: $ARM"
      slim=$kind
      UDID=$(new_device "$position" "${model:-$phone}")
      start_sampler
      mark boot; boot
      mark test; run_tests || failed+=("$ARM")
      stop_sampler
      running_services
      rm -rf "$out/lifecycle.xcresult"
      bench limit 120 xcrun simctl shutdown "$UDID" || true
      bench limit 120 xcrun simctl delete "$UDID" || true
      echo "::endgroup::"
      sleep 15
    done 3< <(python3 -I -c 'import json,os; print("\n".join(json.loads(os.environ["TRIAL"])["arms"]))')
    if [[ ${#failed[@]} -gt 0 ]]; then echo "::error::Failed: ${failed[*]}"; exit 1; fi
    ;;
  build)
    start_sampler; trap finish EXIT
    fresh() { rm -rf build/DerivedData; mark "$1"; shift; build "$@"; }
    fresh plain-1
    fresh no-index COMPILER_INDEX_STORE_ENABLE=NO
    fresh cache-cold COMPILER_INDEX_STORE_ENABLE=NO "${cache[@]}"
    mark size; du -sh "$RUNNER_TEMP/cas"
    fresh cache-warm COMPILER_INDEX_STORE_ENABLE=NO "${cache[@]}"
    edit app
    fresh cache-app-edit COMPILER_INDEX_STORE_ENABLE=NO "${cache[@]}"
    edit base
    fresh cache-base-package-edit COMPILER_INDEX_STORE_ENABLE=NO "${cache[@]}"
    git checkout -q -- App; rm Packages/XMPPProtocol/Sources/XMPPProtocol/BenchmarkEdit.swift
    fresh plain-2
    ;;
  apps)
    start_sampler; trap finish EXIT
    prepare_settings
    settings+=(CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO "CODE_SIGN_IDENTITY=")
    mark device
    bench run "$out" device xcodebuild build -project HausXMPP.xcodeproj -scheme HausXMPP -configuration Debug \
      -destination 'generic/platform=iOS' -derivedDataPath build/DerivedData "${settings[@]}"
    mark mac
    bench run "$out" mac xcodebuild test -project HausXMPP.xcodeproj -scheme HausXMPPMac -destination 'platform=macOS' \
      -derivedDataPath build/DerivedData "${settings[@]}"
    grep -E 'Executed [1-9]|Test run with' "$out/mac.log" | tail -3
    ;;
  packages)
    start_sampler; trap finish EXIT
    for package in XMPPProtocol MessageStore OMEMOCrypto OMEMO MessagingCore MediaImport; do
      mark "$package"
      bench run "$out" "swift" swift test --package-path "Packages/$package" --scratch-path "$RUNNER_TEMP/spm" --parallel
      grep -E 'Build complete|Test run with|Executed [1-9]' "$out/swift.log" | tail -4
    done
    du -sh "$RUNNER_TEMP/spm"
    ;;
esac
