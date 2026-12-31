#!/usr/bin/env bash
# Books-only fixed private source. All private logs and APKs stay on runner.
set +x
set -euo pipefail
umask 077
phase=${1:-}
if [[ "$phase" == inner ]]; then
  private="$RUNNER_TEMP"; public="$BOOKS_PUBLIC_TOOLS"; src="$private/source"
  cd "$src"
  [[ "$(git rev-parse HEAD)" == 50ae1ee4e9bd3e131360ac9182c2f191aa149df6 && ! -e signing ]]
  echo 'BOOKS_STAGE: 1'
  mkdir -p "$private/host"
  find books/android/core/src/main/java books/android/core/src/test/java common/core/src/main/java common/core/src/testFixtures/java -name '*.java' | LC_ALL=C sort > "$private/host-sources"
  java -jar "$public/ecj.jar" -proc:none -source 1.8 -target 1.8 -encoding UTF-8 -d "$private/host" @"$private/host-sources"
  java -cp "$private/host" com.books.xp3.SelfTest
  echo 'BOOKS_STAGE: 2'
  bt="$public/android-37.0"
  bash .github/scripts/books-fast-build.sh "$bt" "$public/android-11/android.jar" "$public/ecj.jar" "$private/candidate"
  keytool -genkeypair -keystore "$private/test.p12" -storetype PKCS12 -storepass android -keypass android -alias test -keyalg RSA -keysize 2048 -validity 3 -dname 'CN=Disposable Books QA' >/dev/null 2>&1
  "$bt/apksigner" sign --ks "$private/test.p12" --ks-key-alias test --ks-pass pass:android --key-pass pass:android --out "$private/test.apk" "$private/candidate/books.apk"
  "$bt/apksigner" verify "$private/test.apk"
  echo 'BOOKS_STAGE: 3'
  python3 - "$private" <<'PY'
import hashlib,zipfile,re,sys,pathlib
p=pathlib.Path(sys.argv[1])
def identity(apk):
    h=hashlib.sha256()
    with zipfile.ZipFile(apk) as z:
        names=sorted(i.filename for i in z.infolist() if not i.is_dir() and not re.fullmatch(r'META-INF/(MANIFEST\.MF|[^/]+\.(SF|RSA|DSA|EC))',i.filename,re.I))
        assert len(names)==len(set(names))
        for n in names: h.update(n.encode()+b'\0'+hashlib.sha256(z.read(n)).digest())
        return h.hexdigest(),hashlib.sha256(z.read('AndroidManifest.xml')).hexdigest()
a=identity(p/'candidate/books.apk');b=identity(p/'test.apk');assert a==b
(p/'payload-proof').write_text(a[0]+'\n'+a[1]+'\n')
PY
  sha256sum "$private/test.apk" > "$private/test.sha"
  test -c /dev/kvm
  sudo chown "$(id -u):$(id -g)" /dev/kvm
  mkdir -p "$ANDROID_AVD_HOME"
  echo no | "$ANDROID_HOME/cmdline-tools/latest/bin/avdmanager" create avd -n books-qa -k 'system-images;android-30;default;x86_64' -f
  "$ANDROID_HOME/emulator/emulator" -avd books-qa -port 5554 -no-window -no-audio -no-boot-anim -no-snapshot -accel on -gpu swiftshader_indirect >"$private/logs/emulator.log" 2>&1 &
  ep=$!
  trap 'adb emu kill >/dev/null 2>&1 || kill "$ep" 2>/dev/null || true' EXIT
  timeout 120 adb wait-for-device
  ready=0
  for attempt in {1..90}; do
    if [[ "$(adb shell getprop sys.boot_completed | tr -d '\r')" == 1 ]] && adb shell pm path android >/dev/null 2>&1; then ready=1; break; fi
    kill -0 "$ep" || break; sleep 2
  done
  [[ "$ready" == 1 ]]
  mapfile -t devices < <(adb devices | awk '$2=="device" {print $1}')
  [[ ${#devices[@]} == 1 && "${devices[0]}" == emulator-5554 && "$(adb shell getprop ro.build.version.sdk | tr -d '\r')" == 30 ]]
  adb root; timeout 40 adb wait-for-device
  [[ "$(adb shell id -u | tr -d '\r')" == 0 ]]
  for setting in window_animation_scale transition_animation_scale animator_duration_scale; do adb shell settings put global "$setting" 0; done
  adb shell wm size 240x320; adb shell wm density 160
  adb shell input keyevent KEYCODE_WAKEUP; adb shell wm dismiss-keyguard
  adb shell svc wifi disable; adb shell svc data disable
  echo 'BOOKS_STAGE: 4'
  adb install "$private/test.apk"
  echo 'BOOKS_STAGE: 5'
  BOOKS_TEST_ROOT=1 python3 .github/tests/smoke.py
  sha256sum -c "$private/test.sha"
  echo 'BOOKS_STAGE: 6'
  exit
fi
[[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REPOSITORY:-}" == Shomer-TCL/shomer-ci && "${GITHUB_EVENT_NAME:-}" == workflow_dispatch && "${GITHUB_REF:-}" == refs/heads/main ]]
private="$RUNNER_TEMP/private-app-qa"
archives="$HOME/.cache/shomer-books-public"
public="$RUNNER_TEMP/books-public-tools"
case "$phase" in
  tools)
    mkdir -p "$archives" "$public"
    fetch() {
      local url=$1 name=$2 sha=$3 cmd=$4
      if ! printf '%s  %s\n' "$sha" "$archives/$name" | "$cmd" -c --status; then
        if ! curl -fsSL --retry 2 --max-time 120 "$url" -o "$archives/$name"; then
          [[ "$name" == ecj.jar ]] || return 1
          curl -fsSL --retry 2 --max-time 120 "https://repo1.maven.org/maven2/org/eclipse/jdt/ecj/3.42.0/ecj-3.42.0.jar" -o "$archives/$name"
        fi
      fi
      printf '%s  %s\n' "$sha" "$archives/$name" | "$cmd" -c
    }
    fetch https://dl.google.com/android/repository/build-tools_r37_linux.zip build-tools.zip 70954e99f4c3d9d46ee70fa32624672fe7cd6ebe sha1sum
    fetch https://dl.google.com/android/repository/platform-30_r03.zip platform.zip f3f5b75744dbf6ee6ed3e8174a71e513bfee502d0bc3463ea97e517bff68d84e sha256sum
    fetch https://repo.maven.apache.org/maven2/org/eclipse/jdt/ecj/3.42.0/ecj-3.42.0.jar ecj.jar 29f6d3918ee02db4400c103bc25dd90a22491c3a395867d9393070cb96a7dd29 sha256sum
    unzip -q "$archives/build-tools.zip" -d "$public"
    unzip -q "$archives/platform.zip" -d "$public"
    cp "$archives/ecj.jar" "$public/"
    packages=()
    [[ -x "$ANDROID_HOME/platform-tools/adb" ]] || packages+=(platform-tools)
    [[ -x "$ANDROID_HOME/emulator/emulator" ]] || packages+=(emulator)
    [[ -f "$ANDROID_HOME/system-images/android-30/default/x86_64/system.img" ]] || packages+=('system-images;android-30;default;x86_64')
    if (( ${#packages[@]} )); then "$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager" --install "${packages[@]}"; fi
    ;;
  run)
    mkdir -p "$private/home" "$private/tmp" "$private/avd" "$private/logs"
    if env -i HOME="$private/home" TMPDIR="$private/tmp" ANDROID_USER_HOME="$private/home/.android" ANDROID_AVD_HOME="$private/avd" ANDROID_HOME="$ANDROID_HOME" ANDROID_SDK_ROOT="$ANDROID_HOME" JAVA_HOME="$JAVA_HOME_21_X64" PATH="$JAVA_HOME_21_X64/bin:$ANDROID_HOME/platform-tools:$ANDROID_HOME/emulator:$ANDROID_HOME/cmdline-tools/latest/bin:/usr/local/bin:/usr/bin:/bin" ANDROID_SERIAL=emulator-5554 RUNNER_TEMP="$private" BOOKS_PUBLIC_TOOLS="$public" LANG=C.UTF-8 bash "$(realpath "$0")" inner >"$private/logs/books.log" 2>&1; then
      mapfile -t proof < "$private/payload-proof"
      [[ ${#proof[@]} == 2 && "${proof[0]}" =~ ^[0-9a-f]{64}$ && "${proof[1]}" =~ ^[0-9a-f]{64}$ ]]
      printf 'Exact release-tested unsigned payload SHA256: %s\nExact release-tested manifest SHA256: %s\n' "${proof[@]}"
      echo 'Books host and native QA: PASS'
    else
      stage=$(grep -Eo '^BOOKS_STAGE: [1-6]$' "$private/logs/books.log" | tail -1 || true)
      [[ "$stage" =~ ^BOOKS_STAGE:\ [1-6]$ ]] && printf '%s FAIL\n' "$stage"
      # Print only fixed stage IDs for synthetic fixture checkpoints.
      echo 'Books host/native QA: FAIL'; exit 1
    fi
    ;;
  *) exit 2 ;;
esac
