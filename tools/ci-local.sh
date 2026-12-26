#!/bin/bash
# Local counterpart to .github/workflows/ci.yml. Still hosted-only: WinUI x64/arm64
# builds, shipping inventory and Windows desktop smoke, native Windows media and
# cross-OS E2E comparison, and the macOS 26 runtime and Xcode 26 compiler.
# Needs Xcode with a macOS 26+ SDK, .NET 10, Python 3 and Node 22+/npm. Dependencies
# go in a temporary venv unless VOXCLIP_CI_PYTHON names a prepared interpreter.
# --only runs the selected lane and its prerequisites, without certifying HEAD.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$root"
lanes=(python-setup swift-debug-build swift-release-build dotnet-build hygiene recorder hevc-fixture
       release-checks swift-app swift-media swift-caption swift-core swift-scene macos-e2e caption-parity
       dotnet-core dotnet-media dotnet-ui harness plan-parity release-boundary release-bundle)

usage() { echo 'Usage: tools/ci-local.sh [--list | --only <lane>]'; }
die() { echo "$*" >&2; exit 1; }
only=''
case "$#:${1:-}" in
  0:) ;;
  1:--list) printf '%s\n' "${lanes[@]}"; exit 0 ;;
  1:--help) usage; exit 0 ;;
  2:--only)
    only=$2
    found=false
    for lane in "${lanes[@]}"; do [[ $lane != "$only" ]] || found=true; done
    "$found" || die "Unknown lane: $only (see --list)"
    ;;
  *) usage >&2; exit 2 ;;
esac

sha=$(git rev-parse HEAD)
clean_inputs() {
  git diff --quiet "$sha" -- &&
    [[ -z $(git ls-files --others --exclude-standard -- . ':!tools/ci-local.sh') ]] &&
    [[ $(git rev-parse HEAD) == "$sha" ]]
}
if [[ -z $only ]]; then
  clean_inputs || die 'Run the full gate on a clean checkout; use --only to test local edits.'
fi

temp_root=${TMPDIR:-/tmp}
base_python=${VOXCLIP_CI_PYTHON:-$(command -v python3.12 || command -v python3)}
logs=$(mktemp -d "${temp_root%/}/voxclip-ci.XXXXXX")
scratch=$(mktemp -d /private/tmp/vci.XXXXXX)
python=${VOXCLIP_CI_PYTHON:-$scratch/venv/bin/python}
mac="$root/apps/macos"
windows="$root/apps/windows"
net_cli="$windows/src/VoxClip.Cli/bin/Release/net10.0/voxclip-cli"
ui='tests/VoxClip.Core.Tests/Tracks/win-ui'
jobs=4
swift_jobs=${VOXCLIP_SWIFT_JOBS:-$jobs}
max_lanes=4
# The scene client's tests without a web view run with the core tests; every other scene suite draws pages in
# swift-scene. Both run one test at a time (doc/spec/scenes.md section 16).
scene_fast='VoxClipSceneClientTests\.(FolderTests|WireAndPixelTests|PageTextTests|CheckerLogicTests|CheckerMemoryTests|MatchTests|HelperLocationTests)'
# The drawn-frame cache (VoxClipScenesTests): its files, keys and folders without a page; SceneDrawTests draws pages.
scenes_fast='VoxClipScenesTests\.(SceneFrameStoreTests|SceneDrawOrderTests|SceneFrameKeyTests|SceneAssetsTests|SceneRenderInputTests|SceneCaptionTests)'

while IFS= read -r name; do
  case "$name" in VOXCLIP_*) [[ $name == VOXCLIP_CI_PYTHON ]] || unset "$name" ;; esac
done < <(compgen -e)
export CI=true DOTNET_NOLOGO=1 DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1
export VOXCLIP_LIVE_TESTS=0 VOXCLIP_TEST_DOWNLOAD=0 VOXCLIP_UI_TESTS=0 VOXCLIP_NO_KEYCHAIN=1
export VOXCLIP_SHARED_DIR="$root/shared" VOXCLIP_WATCHDOG_NO_SUDO=1
export VOXCLIP_SCHEMA_PYTHON="$python" VOXCLIP_CAPTION_PYTHON="$python" VOXCLIP_PLAN_PYTHON="$python"
export VOXCLIP_REQUIRE_SCHEMA_PYTHON=1 VOXCLIP_REQUIRE_CAPTION_PYTHON=1

python_setup() {
  if [[ -z ${VOXCLIP_CI_PYTHON:-} ]]; then
    "$base_python" -m venv "$scratch/venv"
    "$python" -m pip install -r tools/captions/requirements.txt -r tools/media/requirements.txt
  fi
  "$python" -I -c 'import jsonschema, numpy, fontTools, uharfbuzz, regex, PIL'
}

swift_build() (
  config=$1
  cd "$mac"
  sdk=$(xcrun --sdk macosx --show-sdk-version)
  [[ ${sdk%%.*} -ge 26 ]] || die "macOS SDK $sdk is older than 26"
  build_args=(build -c "$config" --jobs "$swift_jobs" --build-tests)
  if [[ $config == release ]]; then build_args+=(-Xswiftc -enable-testing); fi
  TMPDIR="$temp_root" swift "${build_args[@]}"
  TMPDIR="$temp_root" swift build -c "$config" --show-bin-path > "$scratch/$config.bin"
  test -x "$(cat "$scratch/$config.bin")/voxclip-cli"
  TMPDIR="$temp_root" swift test list -c "$config" --skip-build --disable-swift-testing > "$scratch/$config.xctest"
)

swift_tests() (
  config=$1 target=$2 include=$3 exclude=${4:-}
  if [[ $target == VoxClipCoreTests || $target == VoxClipAppTests ]]; then
    export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=${SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH:-4}
  fi
  if [[ $target == VoxClipSceneClientTests || $target == VoxClipScenesTests ]]; then
    export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=1 VOXCLIP_REQUIRE_SCENE_PAGES=1
  fi
  cd "$mac"
  bin=$(cat "$scratch/$config.bin")
  bundle="$bin/$target.xctest"
  [[ -d $bundle ]] || bundle="$bin/VoxClipPackageTests.xctest"
  executable="$bundle/Contents/MacOS/$(basename "$bundle" .xctest)"
  test -f "$executable" || die "Missing Swift test bundle for $target ($config)"
  selectors=''
  while IFS= read -r test_id; do
    if [[ $test_id =~ $include && ( -z $exclude || ! $test_id =~ $exclude ) ]]; then
      selectors=${selectors:+$selectors,}$test_id
    fi
  done < "$scratch/$config.xctest"
  if [[ -n $selectors ]]; then
    xcrun xctest -XCTest "$selectors" "$bundle"
  fi
  helper="$(dirname "$(xcrun --find swift)")/../libexec/swift/pm/swiftpm-testing-helper"
  developer=$(cd "$(dirname "$(xcrun --find xctest)")/../.." && pwd)
  platform="$developer/Platforms/MacOSX.platform/Developer"
  filters=(--filter "$include")
  if [[ -n $exclude ]]; then filters+=(--skip "$exclude"); fi
  "$base_python" scripts/test-watchdog.py --label "$lane" --stacks-dir "$logs/$lane-stacks" -- \
    /usr/bin/env DYLD_FRAMEWORK_PATH="$platform/Library/Frameworks" DYLD_LIBRARY_PATH="$platform/usr/lib" \
      "$helper" --test-bundle-path "$executable" "${filters[@]}" "$executable" --testing-library swift-testing
)

dotnet_build() (
  cd "$windows"
  flags=(-c Release -m:1 -nodeReuse:false -p:UseSharedCompilation=false)
  dotnet build VoxClip.CrossPlatform.slnf "${flags[@]}"
  dotnet build "$ui/VoxClip.Ui.Tests.csproj" "${flags[@]}"
)

dotnet_tests() (
  cd "$windows"
  case "$1" in
    core) dotnet test --project tests/VoxClip.Core.Tests/VoxClip.Core.Tests.csproj -c Release --no-build --max-threads "$jobs" ;;
    media) dotnet test --project tests/VoxClip.Media.Tests/VoxClip.Media.Tests.csproj -c Release --no-build \
             --filter 'Category!=RequiresFFmpeg&Category!=RequiresWindows' --max-threads "$jobs" ;;
    ui) cd "$ui"; dotnet .artifacts/bin/Release/net10.0/VoxClip.Ui.Tests.dll -maxThreads "$jobs" ;;
  esac
)

e2e() {
  VOXCLIP_CLI="$(cat "$scratch/release.bin")/voxclip-cli"
  export VOXCLIP_CLI
  export VOXCLIP_REQUIRE_E2E=1 VOXCLIP_E2E_OUT="$logs/macos-e2e-reports"
  swift_tests release VoxClipMediaTests MediaCliE2ETests
  "$python" - "$VOXCLIP_E2E_OUT" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, 'tools/parity')
from compare_e2e import load_reports
_, errors = load_reports(Path(sys.argv[1]), 'macos')
if errors:
    raise SystemExit('\n'.join(errors))
print('Validated ten structured macOS CLI E2E reports')
PY
}

caption_parity() {
  mac_cli="$(cat "$scratch/release.bin")/voxclip-cli"
  fixtures="$root/shared/fixtures/captions"
  out="$logs/caption-parity"
  mkdir -p "$out/swift" "$out/dotnet" "$out/diff"
  for fixture in "$fixtures"/layout/*.json; do
    "$mac_cli" render-caption --case "$fixture" --out "$out/swift"
    "$net_cli" render-caption --case "$fixture" --out "$out/dotnet"
  done
  "$mac_cli" render-caption --tiles "$fixtures/preview-tiles.json" --out "$out/swift"
  "$net_cli" render-caption --tiles "$fixtures/preview-tiles.json" --out "$out/dotnet"
  result=0
  compare_captions "$out/swift" "$out/dotnet" "$out/diff/swift-vs-dotnet" || result=1
  compare_captions "$fixtures/golden" "$out/swift" "$out/diff/golden-vs-swift" || result=1
  compare_captions "$fixtures/golden" "$out/dotnet" "$out/diff/golden-vs-dotnet" || result=1
  return "$result"
}

compare_captions() {
  "$python" -I tools/captions/compare_overlays.py --dirs "$1" "$2" --diff-dir "$3"
}

check_drift() {
  git diff --exit-code
  untracked=$(git ls-files --others --exclude-standard)
  [[ -z $untracked ]] || die "Generated files are not tracked: $untracked"
}

hygiene() (
  snapshot="$TMPDIR/checkout"
  git clone --quiet --shared --no-checkout "$root" "$snapshot"
  git -C "$snapshot" checkout --quiet --detach "$sha"
  git diff --binary "$sha" -- | git -C "$snapshot" apply --index --allow-empty
  cd "$snapshot"
  if [[ -f tools/fixtures/editing/package-lock.json ]]; then npm ci --prefix tools/fixtures/editing; fi
  if compgen -G 'tools/fixtures/editing/reference/*.ts' >/dev/null; then
    npm --prefix tools/fixtures/editing run generate
  else
    "$python" - <<'PY'
import json
from pathlib import Path
root = Path('shared/fixtures/editing')
for path in root.rglob('*.json'):
    data = json.loads(path.read_text(encoding='utf-8'))
    if data.get('schema') != 'voxclip-editing-fixture/1' or data.get('id') != path.relative_to(root).with_suffix('').as_posix():
        raise SystemExit(f'{path}: bad schema or id')
PY
  fi
  npm --prefix tools/fixtures/llm run generate
  check_drift
  for generator in tools/fixtures/voice-lab/generate*.py; do "$python" "$generator"; done
  "$python" tools/fixtures/voice-lab/check_drift.py
  check_drift
  for generator in five_questions normalization relink timestamps; do
    "$python" "tools/fixtures/projects/generate_$generator.py"
  done
  check_drift
  for generator in gen_fixtures gen_cards gen_gallery gen_card_colors gen_box_text_colors check_drift; do
    "$python" "tools/captions/$generator.py"
  done
  check_drift
  "$python" tools/captions/check_styles.py
  "$python" tools/schemas/validate.py
  if [[ -f tools/design/package-lock.json ]]; then npm ci --prefix tools/design; fi
  npm --prefix tools/design run generate
  npm --prefix tools/design test
  check_drift
  bash tools/release/check-version.sh
  "$python" tools/skills/check_boundary.py
  "$python" -m unittest discover -s tools/skills -p 'test_*.py'
  for suite in tools/release tools/parity tools/voice-lab tools/media/tests; do
    "$python" -m unittest discover -s "$suite" -p 'test_*.py'
  done
  "$python" tools/voice-lab/check.py
  "$python" tools/media/check_budget.py
  node site/build.mjs --release site/fixtures/latest.json
  npm --prefix site test
  hygiene_files
)

hygiene_files() {
  "$python" - <<'PY'
import json
import os
import re
import subprocess
from pathlib import Path

def files(*paths):
    return [Path(os.fsdecode(path)) for path in subprocess.check_output(
        ['git', 'ls-files', '-z', '--', *paths]).split(b'\0') if path]

for path in files('shared/*.json', 'shared/**/*.json', 'shared/**/*.voxclip', 'skills-lock.json'):
    try:
        json.loads(path.read_text(encoding='utf-8'))
    except ValueError as error:
        raise SystemExit(f'{path}: invalid JSON ({error})') from None

secret = re.compile(rb'''sk-ant-(?:api|admin)[0-9]{2}-[A-Za-z0-9_-]{80,}|sk-proj-[A-Za-z0-9_-]{80,}|xai-[A-Za-z0-9]{70,}|AIza[0-9A-Za-z_-]{35}|gh[pousr]_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{80,}|-----BEGIN (?:[A-Z]+ )?PRIVATE KEY-----|sk_[0-9a-f]{48}|(?:AZURE_CLIENT_SECRET|AZURE_SIGNING_KVS)\s*=\s*[^\s<$"'{}]{8,}''')
failed = False
for path in files():
    if not path.name.endswith('.env.example') and any(part == '.env' or part.startswith(('.env.', 'azure-signing')) for part in path.parts):
        print(f'{path}: tracked environment or signing file')
        failed = True
    if path.is_symlink() or not path.is_file():
        continue
    data = path.read_bytes()
    if b'\0' not in data and secret.search(data):
        print(f'{path}: possible tracked secret (value omitted)')
        failed = True
    if path.suffix == '.ps1' and not data.isascii():
        print(f'{path}: PowerShell must be ASCII')
        failed = True
raise SystemExit(int(failed))
PY
}

release_bundle() (
  cd "$mac"
  dist="$TMPDIR/dist"
  TMPDIR="$temp_root" VOXCLIP_DIST_DIR="$dist" ./bundle.sh
  export APP_BUNDLE="$dist/VoxClip.app"
  frameworks="$APP_BUNDLE/Contents/Frameworks"
  [[ -n $(find "$frameworks" -maxdepth 1 \( -name '*.framework' -o -name '*.dylib' \) -print -quit) ]]
  /bin/bash -c 'source scripts/release-common.sh && framework_notice_gate'
)

run_lane() {
  local lane=$1
  set +m
  export VOXCLIP_DATA_DIR="$scratch/$lane/data" TMPDIR="$scratch/$lane/tmp/"
  mkdir -p "$VOXCLIP_DATA_DIR" "$TMPDIR"
  case "$lane" in
    python-setup) python_setup ;;
    swift-debug-build) swift_build debug ;;
    swift-release-build) swift_build release ;;
    dotnet-build) dotnet_build ;;
    swift-app) swift_tests debug VoxClipAppTests VoxClipAppTests ;;
    swift-core)
      swift_tests debug VoxClipCoreTests VoxClipCoreTests
      swift_tests debug VoxClipSceneClientTests "$scene_fast"
      swift_tests debug VoxClipScenesTests "$scenes_fast"
      ;;
    swift-scene)
      swift_tests debug VoxClipSceneClientTests VoxClipSceneClientTests "$scene_fast"
      swift_tests debug VoxClipScenesTests VoxClipScenesTests "$scenes_fast"
      ;;
    swift-media) swift_tests debug VoxClipMediaTests VoxClipMediaTests 'CaptionParityTests|PersonMask' ;;
    swift-caption)
      swift_tests debug VoxClipMediaTests CaptionParityTests
      swift_tests debug VoxClipMediaTests PersonMask
      ;;
    macos-e2e) e2e ;;
    dotnet-*) dotnet_tests "${lane#dotnet-}" ;;
    harness)
      "$python" tools/schemas/test_harness_contract.py
      (cd "$windows"; VOXCLIP_CLI="$net_cli.dll" \
        "$python" ../../tools/schemas/test_harness_contract.py -k overlay_proposal)
      ;;
    plan-parity)
      VOXCLIP_MAC_CLI="$(cat "$scratch/release.bin")/voxclip-cli" VOXCLIP_WIN_CLI="$net_cli" \
        bash tools/parity/plan_parity.sh
      ;;
    caption-parity) caption_parity ;;
    release-checks)
      "$base_python" apps/macos/scripts/test_release.py
      swift tools/ci/macos-encoder-probe.swift "$(xcrun --sdk macosx --show-sdk-version)" \
        || echo 'Warning: diagnostic encoder probe failed'
      ;;
    release-boundary) "$base_python" tools/voice-lab/check_release_boundary.py --bin-path "$(cat "$scratch/release.bin")" ;;
    release-bundle) release_bundle ;;
    recorder)
      swift test --package-path tools/media/sckrec --jobs 2 -Xswiftc -Xfrontend \
        -Xswiftc -warn-long-expression-type-checking=300
      ;;
    hevc-fixture)
      swift tools/fixtures/media/generate.swift --win-hevc "$TMPDIR/hevc.mp4"
      swift tools/fixtures/media/generate.swift --verify-win-hevc "$TMPDIR/hevc.mp4"
      ;;
    hygiene) hygiene ;;
  esac
}

deps() {
  case "$1" in
    swift-release-build) echo swift-debug-build ;;
    swift-app|swift-media|swift-caption|swift-core|swift-scene) echo python-setup swift-debug-build ;;
    macos-e2e) echo python-setup swift-release-build ;;
    dotnet-core|dotnet-media) echo python-setup dotnet-build ;;
    dotnet-ui) echo dotnet-build ;;
    harness) echo python-setup swift-debug-build dotnet-build ;;
    plan-parity|caption-parity) echo python-setup swift-release-build dotnet-build ;;
    release-boundary) echo swift-release-build ;;
    hygiene) echo python-setup ;;
  esac
}

count_tests() {
  # Strip colour codes first: the xUnit runner can colour its summary line even when it writes to a log file.
  awk '
    { gsub(/\033\[[0-9;]*m/, "") }
    /Test run with [0-9]+ test/ { for (field = 1; field < NF; field++) if ($field == "with") swift += $(field + 1) }
    $1 == "Executed" { xctest = $2 }
    $1 == "Ran" && $3 ~ /^tests?$/ { python += $2 }
    $1 == "total:" { net += $2 }
    $1 ~ /^VoxClip\./ && $2 == "Total:" { net += $3 }
    /tests [0-9]+$/ { if ($1 != "Ran") node += $NF }
    END { print swift + xctest + python + net + node }
  ' "$1"
}

selected=''
select_lane() {
  local name=$1 dep
  case " $selected " in *" $name "*) return ;; esac
  selected="$selected $name"
  for dep in $(deps "$name"); do select_lane "$dep"; done
}
if [[ -n $only ]]; then select_lane "$only"; else selected="${lanes[*]}"; fi

pids=() starts=() failed=0 active=0 gate_ok=false
cleanup() {
  local pid
  for pid in "${pids[@]+${pids[@]}}"; do kill -TERM -- "-$pid" 2>/dev/null || true; done
  for pid in "${pids[@]+${pids[@]}}"; do wait "$pid" 2>/dev/null || true; done
  rm -rf "$scratch"
  printf 'Logs: %s\n' "$logs"
  if "$gate_ok"; then printf 'LOCAL CI OK %s\n' "$sha"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

report() {
  local name=$1 result=$2 duration=$3 count=$4 detail=${5:-}
  printf '%-20s %-4s %4ss  tests=%s%s\n' "$name" "$result" "$duration" "$count" "$detail"
  printf '%s\n' "$result" > "$scratch/$name.result"
  [[ $result == PASS ]] || failed=1
}

while :; do
  pending=0
  for index in "${!lanes[@]}"; do
    lane=${lanes[$index]}
    case " $selected " in *" $lane "*) ;; *) continue ;; esac
    [[ ! -f $scratch/$lane.result ]] || continue
    pending=1
    if [[ -n ${pids[$index]:-} ]]; then
      kill -0 "${pids[$index]}" 2>/dev/null && continue
      result=PASS
      wait "${pids[$index]}" || result=FAIL
      unset 'pids[index]'
      active=$((active - 1))
      count=$(count_tests "$logs/$lane.log")
      case "$lane:$count" in
        swift-app:0|swift-media:0|swift-caption:0|swift-core:0|swift-scene:0|macos-e2e:0|dotnet-core:0|dotnet-media:0|dotnet-ui:0|recorder:0)
          echo 'No tests reported' >> "$logs/$lane.log"; result=FAIL ;;
      esac
      report "$lane" "$result" "$((SECONDS - starts[index]))" "$count"
      rm -rf "${scratch:?}/${lane:?}"
      continue
    fi
    dependencies=$(deps "$lane")
    if [[ $lane == release-bundle ]]; then
      for reader in swift-debug-build swift-release-build swift-app swift-media swift-caption swift-core swift-scene \
                    macos-e2e harness plan-parity caption-parity release-boundary; do
        case " $selected " in *" $reader "*) dependencies="$dependencies $reader" ;; esac
      done
    fi
    ready=true
    for dep in $dependencies; do
      if [[ ! -f $scratch/$dep.result ]]; then
        ready=false
      elif [[ $(cat "$scratch/$dep.result") == FAIL && $lane != release-bundle ]]; then
        report "$lane" FAIL 0 0 " (blocked by $dep)"
        ready=false
        break
      fi
    done
    if "$ready" && (( active < max_lanes )); then
      starts[index]=$SECONDS
      set -m
      run_lane "$lane" > "$logs/$lane.log" 2>&1 &
      pids[index]=$!
      set +m
      active=$((active + 1))
    fi
  done
  (( pending )) || break
  sleep 1
done

(( failed == 0 )) || exit 1
if [[ -z $only ]]; then
  clean_inputs || die 'Checkout changed during the gate; rerun on a clean checkout.'
  gate_ok=true
fi
