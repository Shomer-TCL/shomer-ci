#!/usr/bin/env bash
# Trusted public orchestration only. Private source, logs, keys and outputs
# remain in the single disposable hosted runner. No private job output is
# passed to other jobs, public caches, summaries, or artifacts.
set +x
set -euo pipefail
umask 077

phase=${1:-}
app=${2:-}
case "$app" in
  books)   wanted=50ae1ee4e9bd3e131360ac9182c2f191aa149df6 ;;
  list)    wanted=493da67d16c1222a6a1b6be40857020328f6558d ;;
  notes)   wanted=0357e61113d41290ef28a5e20fd34ca22517de0b ;;
  print)   wanted=a27a2266436baffaadb35e51c2e5258a515ab280 ;;
  video)   wanted=4b1b2101531701ff2c49e0a1ca8a887a9c275644 ;;
  weather) wanted=5ed04746f7022ea9ec1788f56d12c8851ae9eb97 ;;
  *) echo "Invalid fixed app" >&2; exit 2 ;;
esac
branch=shulem-ci-parallel-cache-dec29
if [[ "$app" == books ]]; then branch=shulem-books-012-redesign; fi
if [[ "$app" == print ]]; then branch=shulem-print-redesign; fi
if [[ "$app" == video ]]; then branch=shulem/video-player-0.1.2; fi
if [[ "$app" == notes ]]; then branch=shulem-notes-viewer-editor-dec30; fi
if [[ "$app" == list ]]; then branch=shulem-list-native-012; fi
if [[ "$app" == weather ]]; then branch=shulem-weather-012; fi
script=$(realpath "$0")
# Outer phases run under the trusted main-only public workflow. Inner phases
# receive an allowlisted environment, deliberately without Actions file commands.
if [[ "$phase" == _build || "$phase" == _native ]]; then
  private=${RUNNER_TEMP:?}
else
  [[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REPOSITORY:-}" == Shomer-TCL/shomer-ci &&
     "${GITHUB_EVENT_NAME:-}" == workflow_dispatch && "${GITHUB_REF:-}" == refs/heads/main ]]
  private="${RUNNER_TEMP:?}/private-app-qa"
fi
source="$private/source"
logs="$private/logs"

tools() {
  local archive="$HOME/.cache/shomer-private-qa/gradle-8.9-bin.zip"
  local sha=d725d707bfabd4dfdc958c624003b3c80accc03f7037b5122c4b1d0ef15cecab
  mkdir -p "$(dirname "$archive")" "$RUNNER_TEMP/public-gradle"
  if ! printf '%s  %s\n' "$sha" "$archive" | sha256sum --check --status; then
    curl --fail --show-error --silent --location --retry 2 \
      https://services.gradle.org/distributions/gradle-8.9-bin.zip -o "$archive"
  fi
  printf '%s  %s\n' "$sha" "$archive" | sha256sum --check --status
  unzip -q "$archive" -d "$RUNNER_TEMP/public-gradle"
  # Reclaim only stock toolchain directories on this disposable hosted
  # runner, before any private checkout or key reaches the job.
  local available_kb
  available_kb=$(df -Pk "$ANDROID_HOME" | awk 'NR==2{print $4}')
  if [[ -n "${AGENT_TOOLSDIRECTORY:-}" ]] && { [[ "$app" != video ]] || (( available_kb < 8*1024*1024 )); }; then
    sudo rm -rf /usr/share/dotnet /opt/ghc /usr/local/.ghcup /usr/local/share/boost "$AGENT_TOOLSDIRECTORY/CodeQL"
  fi
  export JAVA_HOME="$JAVA_HOME_21_X64"
  export PATH="$JAVA_HOME/bin:$ANDROID_HOME/platform-tools:$PATH"
  sdk="$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager"
  if [[ "$app" == video ]]; then
    local packages=()
    [[ -f "$ANDROID_HOME/platforms/android-35/android.jar" ]] || packages+=('platforms;android-35')
    [[ -x "$ANDROID_HOME/build-tools/35.0.1/apksigner" ]] || packages+=('build-tools;35.0.1')
    [[ -x "$ANDROID_HOME/platform-tools/adb" ]] || packages+=(platform-tools)
    [[ -x "$ANDROID_HOME/emulator/emulator" ]] || packages+=(emulator)
    [[ -f "$ANDROID_HOME/system-images/android-30/default/x86_64/system.img" ]] || packages+=('system-images;android-30;default;x86_64')
    if (( ${#packages[@]} )); then "$sdk" --install "${packages[@]}"; fi
  else
    "$sdk" --install 'platforms;android-35' 'build-tools;35.0.1' platform-tools emulator 'system-images;android-30;default;x86_64'
  fi
  test -x "$ANDROID_HOME/build-tools/35.0.1/apksigner"
  test -f "$ANDROID_HOME/platforms/android-35/android.jar"
  test -d "$ANDROID_HOME/system-images/android-30/default/x86_64"
  # Preserve the Video fixture's existing ffmpeg generation.
  if [[ "$app" == video ]] && ! command -v ffmpeg >/dev/null; then
    sudo apt-get update -qq
    sudo apt-get install -y -qq --no-install-recommends ffmpeg
  fi
}

checkout_private() {
  [[ -n "${DEPLOY_KEY:-}" && ! -e "$source" ]]
  # EXIT cleanup must not depend on a function-local variable after unwind.
  sshdir=$(mktemp -d "$private/deploy.XXXXXX")
  trap 'rm -rf -- "$sshdir"' EXIT
  printf '%s\n' "$DEPLOY_KEY" > "$sshdir/key"
  chmod 600 "$sshdir/key"
  unset DEPLOY_KEY
  # Official GitHub Ed25519 host key, not unauthenticated ssh-keyscan output:
  # https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/githubs-ssh-key-fingerprints
  printf '%s\n' 'github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl' > "$sshdir/known_hosts"
  export GIT_SSH_COMMAND="ssh -F /dev/null -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o HostKeyAlgorithms=ssh-ed25519 -o UserKnownHostsFile=$sshdir/known_hosts -o GlobalKnownHostsFile=/dev/null -i $sshdir/key"
  export GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_LFS_SKIP_SMUDGE=1
  git init -q "$source"
  git -C "$source" config core.hooksPath /dev/null
  git -C "$source" remote add origin "git@github.com:Shomer-TCL/$app.git"
  # Sparse partial clone: signing blobs are never fetched into the checkout.
  git -C "$source" fetch --no-tags --depth=1 --filter=blob:none origin "refs/heads/$branch"
  [[ "$(git -C "$source" rev-parse FETCH_HEAD)" == "$wanted" ]]
  git -C "$source" sparse-checkout init --no-cone
  case "$app" in
    notes)
      git -C "$source" sparse-checkout set --no-cone '/.github/' '/common/' '/gradle/' '/notes/' '/build.gradle' '/gradle.properties' '/gradlew' '/settings.gradle' ;;
    video)
      git -C "$source" sparse-checkout set --no-cone '/.github/' '/build.gradle' '/settings.gradle' '/gradle.properties' '/gradlew' '/gradle/' '/video/' ;;
    *)
      git -C "$source" sparse-checkout set --no-cone '/*' '!/signing/' '!/signing.gradle' '!/signing.properties' '!/local.properties' ;;
  esac
  git -C "$source" checkout --detach "$wanted"
  [[ "$(git -C "$source" rev-parse HEAD)" == "$wanted" ]]
  [[ ! -e "$source/signing" && ! -e "$source/signing.gradle" && ! -e "$source/signing.properties" ]]
  # No credentials in .git configuration, and no remote after sparse checkout.
  git -C "$source" remote remove origin
  unset GIT_SSH_COMMAND
  rm -rf -- "$sshdir"
  trap - EXIT
}

# Only a confirmed single Maven Central dependency 429 is retryable. No raw
# Gradle lines are sent to public output or error annotations.
private_gradle() {
  local attempt rc log="$logs/gradle.log"
  local response="Could not (GET|HEAD) 'https://(repo[.]maven[.]apache[.]org|repo1[.]maven[.]org)/maven2/[^']+'[.] Received status code 429 from server: Too Many Requests"
  local delays=(60 180 600)
  for attempt in 0 1 2 3; do
    if "$PUBLIC_GRADLE" --no-daemon --console=plain "$@" >"$log" 2>&1; then return 0; else rc=$?; fi
    if [[ "$attempt" == 3 ]] ||
       ! grep -Fq 'FAILURE: Build failed with an exception.' "$log" ||
       ! grep -Eq 'Could not resolve all (artifacts|files|dependencies)' "$log" ||
       ! grep -Eq "$response" "$log" ||
       grep -E 'Could not (GET|HEAD) ' "$log" | grep -Ev "$response" >/dev/null ||
       grep -Eiq '(^|[[:space:]])(e:|error:|fatal:)[[:space:]]|Compilation error|There were failing tests|Lint found (fatal )?errors|Build completed with [0-9]+ failures|Multiple build failures|Could not parse (POM|module metadata)|No matching variant|Connection timed out|UnknownHostException|PKIX path building failed|Could not find [^ ]+:[^ ]+:' "$log" ||
       [[ $(grep -Fc '* What went wrong:' "$log") != 1 ]]; then
      return "$rc"
    fi
    sleep "${delays[attempt]}"
  done
}

build_private() {
  cd "$source"
  [[ "$(git rev-parse HEAD)" == "$wanted" && ! -e signing ]]
  # These exact single-occurrence CI overlays are the original private
  # workflows' test-only changes, never persisted back to the repository.
  python3 - "$app" <<'PY'
from pathlib import Path
import sys
replacements = {
    "gradle/app.gradle": 'apply from: rootProject.file("signing/signing.gradle")\n'
}
if sys.argv[1] == "weather":
    replacements["weather/android/app/src/main/AndroidManifest.xml"] = '    <uses-permission android:name="android.permission.INTERNET" />\n'
for name, needle in replacements.items():
    p = Path(name)
    text = p.read_text()
    assert text.count(needle) == 1
    p.write_text(text.replace(needle, "", 1))
PY
  if [[ "$app" == print ]]; then
    [[ "$(python3 .github/tests/smoke.py --list-groups)" == '["intake","opens-first","opens-second","replacement"]' ]]
  elif [[ "$app" == weather ]]; then
    python3 -m py_compile .github/scripts/weather-e2e.py
  elif [[ "$app" == video ]]; then
    mkdir -p video/android/app/src/androidTest/assets
    ffmpeg -hide_banner -loglevel error -f lavfi -i 'color=c=blue:s=160x120:r=15' \
      -t 75 -c:v libx264 -profile:v baseline -pix_fmt yuv420p \
      -movflags +faststart video/android/app/src/androidTest/assets/shomer-e2e.mp4
  fi
  tasks=(":$app:core:selfTest" ":$app:app:assembleDebug")
  if [[ "$app" == video ]]; then tasks=(":video:core:selfTest" ":video:app:assembleDebugAndroidTest" ":video:app:assembleRelease"); fi
  private_gradle "${tasks[@]}"
  if [[ "$app" == video ]]; then
    release="$source/video/android/app/build/outputs/apk/release/app-release-unsigned.apk"
    # Android Gradle names the module output video-app or app depending on project setup.
    mapfile -t release_files < <(find "$source/video/android/app/build/outputs/apk/release" -maxdepth 1 -type f -name '*-unsigned.apk')
    [[ ${#release_files[@]} == 1 ]]
    release="${release_files[0]}"
    b="$ANDROID_HOME/build-tools/35.0.1"
    "$b/zipalign" -f 4 "$release" "$private/video-release-aligned.apk"
    test -f "$ANDROID_USER_HOME/debug.keystore"
    "$b/apksigner" sign --ks "$ANDROID_USER_HOME/debug.keystore" --ks-key-alias androiddebugkey \
      --ks-pass pass:android --key-pass pass:android --out "$private/video-release-test.apk" "$private/video-release-aligned.apk"
    "$b/apksigner" verify "$private/video-release-test.apk"
    python3 - "$release" "$private/video-release-test.apk" "$private/video-payload-sha" "$private/video-manifest-sha" <<'PY_DIGEST'
import hashlib, zipfile, re, sys
def identity(apk):
    h=hashlib.sha256()
    with zipfile.ZipFile(apk) as z:
        names=sorted(i.filename for i in z.infolist() if not i.is_dir() and not re.fullmatch(r'META-INF/(MANIFEST\.MF|[^/]+\.(SF|RSA|DSA|EC))',i.filename,re.I))
        assert len(names)==len(set(names))
        for n in names:
            h.update(n.encode()+b'\0'+hashlib.sha256(z.read(n)).digest())
    return h.hexdigest()
a,b=map(identity,sys.argv[1:3])
assert a==b
def manifest(apk):
    with zipfile.ZipFile(apk) as z:
        return hashlib.sha256(z.read("AndroidManifest.xml")).hexdigest()
ma,mb=map(manifest,sys.argv[1:3])
assert ma==mb
open(sys.argv[3],'w').write(a+'\n')
open(sys.argv[4],'w').write(ma+'\n')
PY_DIGEST
    sha256sum "$private/video-release-test.apk" > "$private/video-before.sha256"
  fi
}

video_phase() {
  if [[ "$app" == video ]]; then printf 'VIDEO_RUNNER_STAGE: %d\n' "$1"; fi
}

native_private() {
  video_phase 40
  cd "$source"
  # GitHub-hosted isolated runner only: never pick a physical device.
  test -c /dev/kvm
  video_phase 41
  sudo chown "$(id -u):$(id -g)" /dev/kvm
  mkdir -p "$ANDROID_AVD_HOME"
  video_phase 42
  echo no | "$ANDROID_HOME/cmdline-tools/latest/bin/avdmanager" create avd -n private-qa -k 'system-images;android-30;default;x86_64' -f
  video_phase 43
  "$ANDROID_HOME/emulator/emulator" -avd private-qa -port 5554 -no-window -no-audio -no-boot-anim -no-snapshot -accel on -gpu swiftshader_indirect >"$logs/emulator.log" 2>&1 &
  emulator_pid=$!
  trap 'adb emu kill >/dev/null 2>&1 || kill "$emulator_pid" 2>/dev/null || true' EXIT
  video_phase 44
  timeout 180 adb wait-for-device
  video_phase 45
  local ready=0
  for attempt in {1..120}; do
    if [[ "$(adb shell getprop sys.boot_completed | tr -d '\r')" == 1 ]] && adb shell pm path android >/dev/null 2>&1; then
      ready=1
      break
    fi
    kill -0 "$emulator_pid" || break
    sleep 2
  done
  [[ "$ready" == 1 ]]
  video_phase 46
  mapfile -t devices < <(adb devices | awk '$2=="device" {print $1}')
  [[ ${#devices[@]} == 1 && "${devices[0]}" == emulator-5554 ]]
  [[ "$(adb shell getprop ro.build.version.sdk | tr -d '\r')" == 30 ]]
  video_phase 47
  for setting in window_animation_scale transition_animation_scale animator_duration_scale; do
    adb shell settings put global "$setting" 0
  done
  adb shell input keyevent KEYCODE_WAKEUP
  adb shell wm dismiss-keyguard
  # Original custom smoke fixtures (Video/Weather configure their own view).
  case "$app" in
    books|list|notes|print)
      adb shell wm size 240x320
      adb shell wm density 160
      ;;
  esac
  # Synthetic-only checks, no real printer/location/network.
  video_phase 48
  adb shell svc wifi disable
  adb shell svc data disable
  case "$app" in
    video)
      video_phase 49
      VIDEO_RELEASE_TEST_APK="$private/video-release-test.apk" bash .github/scripts/video-e2e.sh
      video_phase 63
      sha256sum -c "$private/video-before.sha256"
      python3 - "$private/video-release-test.apk" "$private/video-manifest-sha" <<'PY_TESTED_MANIFEST'
import hashlib, zipfile, sys
with zipfile.ZipFile(sys.argv[1]) as z:
    actual=hashlib.sha256(z.read("AndroidManifest.xml")).hexdigest()
assert actual==open(sys.argv[2]).read().strip()
PY_TESTED_MANIFEST
      video_phase 64
      ;;
    weather)
      python3 .github/scripts/weather-e2e.py
      ;;
    *)
      shopt -s nullglob
      apks=("$app/android/app/build/outputs/apk/debug/"*.apk)
      [[ ${#apks[@]} == 1 ]]
      adb install "${apks[0]}"
      if [[ "$app" != print ]]; then
        python3 .github/tests/smoke.py
      else
        # Original private CI had four independently seeded device groups.
        # Run every group on this one fresh emulator, clearing the synthetic
        # app state before each; no build repetition or transferred APK.
        local failed=0 group
        for group in intake opens-first opens-second replacement; do
          if adb shell am force-stop com.shomer.print &&
             adb shell pm clear com.shomer.print | grep -Fxq Success &&
             python3 .github/tests/smoke.py --group "$group"; then
            printf '%s\n' "$group PASS" >> "$private/native-status"
          else
            printf '%s\n' "$group FAIL" >> "$private/native-status"
            failed=1
          fi
        done
        (( failed == 0 ))
      fi
      ;;
  esac
}

isolated_phase() {
  # None of GITHUB_ENV/GITHUB_OUTPUT/GITHUB_PATH/GITHUB_STEP_SUMMARY, tokens,
  # deployment secrets, runtime artifact credentials or SSH key reaches a
  # private build/test process. Private Gradle cache is job-local and erased.
  local step=$1
  mkdir -p "$private/home" "$private/tmp" "$private/avd" "$logs"
  env -i \
    HOME="$private/home" GRADLE_USER_HOME="$private/home/.gradle" TMPDIR="$private/tmp" \
    ANDROID_USER_HOME="$private/home/.android" ANDROID_AVD_HOME="$private/avd" \
    ANDROID_HOME="$ANDROID_HOME" ANDROID_SDK_ROOT="$ANDROID_HOME" JAVA_HOME="$JAVA_HOME_21_X64" \
    PATH="$JAVA_HOME_21_X64/bin:$ANDROID_HOME/platform-tools:$ANDROID_HOME/emulator:$ANDROID_HOME/cmdline-tools/latest/bin:/usr/local/bin:/usr/bin:/bin" \
    ANDROID_SERIAL=emulator-5554 RUNNER_TEMP="$private" CI=true LANG=C.UTF-8 \
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 \
    PUBLIC_GRADLE="$RUNNER_TEMP/public-gradle/gradle-8.9/bin/gradle" \
    bash "$script" "_$step" "$app" >"$logs/$step.log" 2>&1
}

case "$phase" in
  tools)
    # Public tools are restored and saved BEFORE the deploy key is read or
    # any private source exists in this job.
    if bash "$script" _tools "$app" >"$RUNNER_TEMP/public-tools.log" 2>&1; then
      echo "Public tools: PASS"
    else
      echo "Public tools: FAIL"; exit 1
    fi
    ;;
  _tools) tools ;;
  checkout)
    mkdir -p "$logs"
    if bash "$script" _checkout "$app" >"$logs/checkout.log" 2>&1; then
      echo "Exact checkout: PASS"
    else
      echo "Exact checkout: FAIL"; exit 1
    fi
    ;;
  _checkout) checkout_private ;;
  build)
    if isolated_phase build; then
      echo "Host and debug build: PASS"
    else
      echo "Host and debug build: FAIL"; exit 1
    fi
    ;;
  _build) build_private ;;
  native)
    ok=0
    native_rc=0
    if isolated_phase native; then ok=1; else native_rc=$?; fi
    if [[ "$app" == weather && "$ok" == 0 ]]; then
      # Only fixed generic stage numbers, not raw private logs or source.
      case "$native_rc" in
        4[0-9]|5[0-9]|6[0-7]) printf "Weather native phase: %d FAIL\n" "$native_rc" ;;
        *) echo "Weather native phase: setup or unexpected failure" ;;
      esac
      # Optional bounded count only, never the private exception or raw output.
      if [[ -f "$private/weather-native-check-count" ]]; then
        read -r check_count < "$private/weather-native-check-count" || check_count=""
        if [[ "$check_count" =~ ^(0|[1-9][0-9]?|[12][0-9]{2}|300)$ ]]; then
          printf "Weather generic checks passed: %d\n" "$check_count"
        fi
      fi
    fi
    if [[ "$app" == video ]]; then
      if [[ "$ok" == 1 ]]; then
        read -r proof < "$private/video-payload-sha"
        [[ "$proof" =~ ^[0-9a-f]{64}$ ]]
        printf 'Exact release-tested unsigned payload SHA256: %s\n' "$proof"
        read -r manifest_proof < "$private/video-manifest-sha"
        [[ "$manifest_proof" =~ ^[0-9a-f]{64}$ ]]
        printf 'Exact release-tested manifest SHA256: %s\n' "$manifest_proof"
      else
        # Bounded stage only, never the private exception or screenshot.
        # Fixed stage IDs and boolean outcomes only. Never print raw
        # instrumentation, emulator, APK paths or private logs.
        if [[ -f "$logs/native.log" ]]; then
          stage=$(tr -d '\r' < "$logs/native.log" | grep -Eo 'VIDEO_E2E_STAGE: ([1-9]|1[0-2]|2[1-9]|3[0-9]|7[0-8])$' | tail -1 | cut -d' ' -f2 || true)
          if [[ "$stage" =~ ^([1-9]|1[0-2]|2[1-9]|3[0-9]|7[0-8])$ ]]; then printf 'Video native stage: %s FAIL\n' "$stage"; fi
          runner_stage=$(grep -Eo '^VIDEO_RUNNER_STAGE: (4[0-9]|5[0-9]|6[0-4])$' "$logs/native.log" | tail -1 | cut -d' ' -f2 || true)
          if [[ "$runner_stage" =~ ^(4[0-9]|5[0-9]|6[0-4])$ ]]; then printf 'Video runner stage: %s FAIL\n' "$runner_stage"; else echo 'Video runner stage: unavailable'; fi
          if grep -Fq 'VIDEO_E2E_PASS:' "$logs/native.log"; then echo 'Video fixture success marker: yes'; else echo 'Video fixture success marker: no'; fi
          if grep -Fq 'VIDEO_E2E_FAIL:' "$logs/native.log"; then echo 'Video fixture failure marker: yes'; else echo 'Video fixture failure marker: no'; fi
          if grep -Eq '^INSTRUMENTATION_CODE: -1[[:space:]]*$' "$logs/native.log"; then echo 'Video instrumentation success result: yes'; else echo 'Video instrumentation success result: no'; fi
          if grep -Eiq 'INSTRUMENTATION_FAILED|Process crashed|shortMsg=Process crashed|Unable to find instrumentation info' "$logs/native.log"; then echo 'Video instrumentation bootstrap or process crash: yes'; else echo 'Video instrumentation bootstrap or process crash: no'; fi
        else
          echo 'Video runner stage: no native log'
        fi
      fi
    fi
    if [[ "$app" == print ]]; then
      # Report only predefined names and validated PASS/FAIL tokens; never
      # echo raw runner-local logs or arbitrary contents of a status file.
      passed=0
      for group in intake opens-first opens-second replacement; do
        if [[ -f "$private/native-status" ]] && grep -Fxq "$group PASS" "$private/native-status" &&
           ! grep -Fxq "$group FAIL" "$private/native-status"; then
          printf 'Native %s: PASS\n' "$group"
          passed=$((passed+1))
        else
          printf 'Native %s: FAIL\n' "$group"
        fi
      done
      # Fixed bounded fixture stage only; never print private exception or output.
      if [[ -f "$source/.github/tests/print-export-stage" ]]; then
        read -r export_stage < "$source/.github/tests/print-export-stage" || export_stage=""
        if [[ "$export_stage" =~ ^([1-9]|10|11|2[0-9]|30)$ ]]; then
          printf 'Print export stage: %d\n' "$export_stage"
        fi
      fi
      printf 'Native groups passed: %d/4\n' "$passed"
      [[ "$passed" == 4 && "$ok" == 1 ]]
    elif (( ok == 1 )); then
      echo "Native groups passed: 1/1"
    else
      echo "Native groups passed: 0/1"; exit 1
    fi
    ;;
  _native) native_private ;;
  cleanup)
    # Private checkout, build outputs, local Gradle dependencies, synthetic
    # evidence, raw logs, and any failed-checkout remnants are never retained.
    if [[ -d "$private" ]]; then rm -rf -- "$private"; fi
    echo "Private runner-local data discarded"
    ;;
  *) echo "Invalid fixed stage" >&2; exit 2 ;;
esac
