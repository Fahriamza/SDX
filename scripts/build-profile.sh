#!/usr/bin/env bash
# ═══════════════════════════════════════════════════════════════════════════
#  build-profile.sh — dipanggil dari workflow GitHub Actions (build-flutter.yml)
#
#  Input (env):
#    BUILD_TYPE : debug | release
#    PERF_MODE  : fast  | low        (hanya engine flutter)
#    ENGINE     : flutter | native
#    PROJECT_DIR: folder yang berisi pubspec.yaml (default: .)
#
#  Perbaikan versi ini:
#    1. Heredoc mirror.gradle tidak lagi terduplikasi (penyebab Groovy
#       "BUG! exception in phase 'semantic analysis'").
#    2. gradle.properties project dinormalisasi (newline akhir + baris yang
#       menempel, mis. android.nonFinalResIds=falseandroid.xxx=true).
#    3. Retry hanya untuk error jaringan/transient, bukan error konfigurasi.
#    4. Penulisan GITHUB_OUTPUT aman terhadap `set -e`.
# ═══════════════════════════════════════════════════════════════════════════
set -euo pipefail

ENGINE="${ENGINE:-flutter}"
case "$ENGINE" in flutter|native) ;; *) ENGINE=flutter ;; esac
BUILD_TYPE="${BUILD_TYPE:-release}"
PERF_MODE="${PERF_MODE:-fast}"
PROJECT_DIR="${PROJECT_DIR:-.}"

case "$BUILD_TYPE" in debug|release) ;; *) BUILD_TYPE=release ;; esac
case "$PERF_MODE"  in fast|low)      ;; *) PERF_MODE=fast ;; esac

echo "▶ Build profile: type=$BUILD_TYPE perf=$PERF_MODE engine=$ENGINE"

# ── Gradle tuning di level USER (~/.gradle/gradle.properties) ──────────────
GRADLE_HOME_DIR="${GRADLE_USER_HOME:-$HOME/.gradle}"
mkdir -p "$GRADLE_HOME_DIR"
GP="$GRADLE_HOME_DIR/gradle.properties"
{
  echo "org.gradle.daemon=true"
  echo "org.gradle.parallel=true"
  echo "org.gradle.caching=true"
  echo "org.gradle.workers.max=4"
  echo "org.gradle.jvmargs=-Xmx4g -XX:MaxMetaspaceSize=1g -XX:+UseParallelGC -Dfile.encoding=UTF-8"
  echo "kotlin.incremental=true"
  echo "kotlin.daemon.jvmargs=-Xmx2g"
} > "$GP"

# ── Mirror Maven Central (hindari 429 Too Many Requests) ───────────────────
INIT_DIR="$GRADLE_HOME_DIR/init.d"
mkdir -p "$INIT_DIR"
cat > "$INIT_DIR/mirror.gradle" <<'EOF'
beforeSettings { settings ->
  settings.pluginManagement.repositories {
    gradlePluginPortal()
    google()
    maven { url 'https://maven-central.storage-download.googleapis.com/maven2/' }
  }
}
EOF

# ── Helper: tulis output ke GitHub Actions (aman untuk set -e) ─────────────
write_output() {
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "$1" >> "$GITHUB_OUTPUT"
  fi
  return 0
}

# ── Helper: error jaringan/transient yang layak di-retry ───────────────────
is_transient() {
  local log="$1"
  [ -f "$log" ] || return 1
  grep -qiE '429|Too Many Requests|timed out|timeout|Could not resolve|Could not GET|Could not HEAD|Connection reset|UnknownHost|Premature end of Content-Length|SSLHandshake' "$log"
}

# ── Normalisasi gradle.properties milik project ────────────────────────────
# Memperbaiki: tanpa newline di akhir file, dan dua properti yang menempel
# (contoh: android.nonFinalResIds=falseandroid.useFullClasspathForDexingTransform=true)
fix_project_gradle_properties() {
  local dir="$1"
  local f
  while IFS= read -r f; do
    [ -z "$f" ] && continue
    echo "▶ Normalisasi gradle.properties ($f)"
    # pastikan file diakhiri newline
    if [ -s "$f" ] && [ -n "$(tail -c1 "$f")" ]; then
      echo >> "$f"
    fi
    # pisahkan properti yang menempel / dipisah spasi dalam satu baris
    sed -i -E 's/=(true|false)[[:space:]]*((android|org|kotlin|flutter)\.)/=\1\n\2/g' "$f"
    # hapus CR (file dari Windows)
    sed -i 's/\r$//' "$f"
  done < <(find "$dir" -maxdepth 4 -name 'gradle.properties' -not -path '*/node_modules/*' -not -path '*/.gradle/*' 2>/dev/null || true)
}

# ── Paksa versi Gradle wrapper proyek ke versi minimum ─────────────────────
MIN_GRADLE="8.14"
upgrade_gradle_wrapper() {
  local dir="$1"
  local wrapper
  wrapper="$(find "$dir" -maxdepth 6 -path '*/gradle/wrapper/gradle-wrapper.properties' 2>/dev/null | head -n1 || true)"
  if [ -n "$wrapper" ]; then
    echo "▶ Memaksa Gradle wrapper -> $MIN_GRADLE ($wrapper)"
    sed -i -E "s#gradle-[0-9]+(\.[0-9]+)*-(bin|all)\.zip#gradle-${MIN_GRADLE}-bin.zip#" "$wrapper"
    grep -q "gradle-${MIN_GRADLE}-bin.zip" "$wrapper" || echo "⚠ Gradle wrapper tidak berhasil diganti di $wrapper" >&2
  else
    echo "⚠ gradle-wrapper.properties tidak ditemukan di $dir (lanjut tanpa dipaksa)" >&2
  fi
}

# ── Paksa versi Android Gradle Plugin (AGP) ke versi minimum ───────────────
MIN_AGP="8.12.0"
upgrade_agp_version() {
  local dir="$1"
  local f

  while IFS= read -r f; do
    [ -z "$f" ] && continue
    echo "▶ Memaksa AGP (plugins block) -> $MIN_AGP ($f)"
    sed -i -E "s#(com\.android\.application.*version[[:space:]]+)([\"'])[0-9]+(\.[0-9]+)*\2#\1\2${MIN_AGP}\2#" "$f"
    grep -q "\"$MIN_AGP\"" "$f" || echo "⚠ AGP tidak berhasil diganti di $f" >&2
  done < <(find "$dir" -maxdepth 6 \( -name 'settings.gradle' -o -name 'settings.gradle.kts' \) 2>/dev/null | xargs -r grep -l 'com\.android\.application' 2>/dev/null || true)

  while IFS= read -r f; do
    [ -z "$f" ] && continue
    echo "▶ Memaksa AGP (classpath) -> $MIN_AGP ($f)"
    sed -i -E "s#(com\.android\.tools\.build:gradle:)[0-9]+(\.[0-9]+)*#\1${MIN_AGP}#" "$f"
    grep -q "com.android.tools.build:gradle:${MIN_AGP}" "$f" || echo "⚠ AGP (classpath) tidak berhasil diganti di $f" >&2
  done < <(find "$dir" -maxdepth 6 \( -name 'build.gradle' -o -name 'build.gradle.kts' \) 2>/dev/null | xargs -r grep -l 'com\.android\.tools\.build:gradle:' 2>/dev/null || true)

  echo "▶ Diagnosa versi AGP setelah patch:"
  grep -rn "com\.android\.application\|com\.android\.tools\.build:gradle" "$dir" --include=*.gradle --include=*.kts 2>/dev/null || true
}

BUILD_LOG="$(mktemp -t build-profile.XXXXXX.log)"

# ═══ ENGINE NATIVE ═══════════════════════════════════════════════════════
if [ "$ENGINE" = "native" ]; then
  echo "▶ Engine NATIVE (Gradle) type=$BUILD_TYPE"
  cd "$PROJECT_DIR"
  SETTINGS="$(find . -maxdepth 3 \( -name 'settings.gradle' -o -name 'settings.gradle.kts' \) -not -path '*/node_modules/*' | head -n1 || true)"
  if [ -z "$SETTINGS" ]; then
    echo "✖ settings.gradle tidak ditemukan. Pastikan ZIP berisi project Android (settings.gradle + folder app/)." >&2
    exit 1
  fi
  cd "$(dirname "$SETTINGS")"
  ROOT_DIR="$(pwd)"
  fix_project_gradle_properties "$ROOT_DIR"
  upgrade_gradle_wrapper "$ROOT_DIR"
  upgrade_agp_version "$ROOT_DIR"

  if [ -n "${ANDROID_HOME:-}" ] && [ -x "$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager" ]; then
    yes | "$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager" --licenses >/dev/null 2>&1 || true
    CSDK="$(grep -RhoE 'compileSdk(Version)?[ =]+[0-9]+' --include=*.gradle --include=*.kts . 2>/dev/null | grep -oE '[0-9]+$' | sort -nr | head -1 || true)"
    if [ -n "$CSDK" ] && [ ! -d "$ANDROID_HOME/platforms/android-$CSDK" ]; then
      yes | "$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager" "platforms;android-$CSDK" >/dev/null 2>&1 || true
    fi
  fi

  GR="./gradlew"
  if [ -f ./gradlew ]; then chmod +x ./gradlew; else GR="gradle"; echo "⚠ gradlew tidak ada, memakai gradle bawaan runner"; fi
  [ "$BUILD_TYPE" = "debug" ] && TASK="assembleDebug" || TASK="assembleRelease"

  ok=0
  for attempt in 1 2 3; do
    echo "▶ Gradle $TASK (percobaan $attempt)"
    if $GR --no-daemon --stacktrace --warning-mode=summary "$TASK" 2>&1 | tee "$BUILD_LOG"; then
      ok=1; break
    fi
    echo "⚠ Gradle gagal (percobaan $attempt). Error asli ada di log di atas baris ini." >&2
    if [ "$attempt" -lt 3 ] && is_transient "$BUILD_LOG"; then
      echo "↻ Error jaringan/transient terdeteksi, mencoba ulang..." >&2
      sleep $((attempt * 45))
      $GR --stop >/dev/null 2>&1 || true
      rm -rf ~/.gradle/daemon 2>/dev/null || true
    else
      echo "✖ Error bukan jaringan, retry dilewati." >&2
      break
    fi
  done
  [ "$ok" = 1 ] || { echo "✖ Gradle gagal" >&2; exit 1; }

  PAT="*release*.apk"; [ "$BUILD_TYPE" = "debug" ] && PAT="*debug*.apk"
  FOUND="$(find . -path '*/outputs/apk/*' -name "$PAT" -not -name '*unsigned*' | head -n1 || true)"
  [ -z "$FOUND" ] && FOUND="$(find . -path '*/outputs/apk/*' -name '*.apk' | head -n1 || true)"
  if [ -z "$FOUND" ]; then
    echo "✖ APK tidak ditemukan setelah build Gradle." >&2
    exit 1
  fi
  mkdir -p build/app/outputs/flutter-apk
  cp "$FOUND" "build/app/outputs/flutter-apk/app-$BUILD_TYPE.apk"
  APK="build/app/outputs/flutter-apk/app-$BUILD_TYPE.apk"
  echo "✔ APK: $APK ($(du -h "$APK" | cut -f1))"
  write_output "apk_path=$ROOT_DIR/$APK"
  exit 0
fi

# ═══ ENGINE FLUTTER ══════════════════════════════════════════════════════
if [ "$PERF_MODE" = "low" ]; then
  PLATFORMS="android-arm,android-arm64"
else
  PLATFORMS="android-arm64"
fi

cd "$PROJECT_DIR"
fix_project_gradle_properties "$(pwd)"
upgrade_gradle_wrapper "$(pwd)"
upgrade_agp_version "$(pwd)"
flutter pub get

FLAGS=(--"$BUILD_TYPE" --target-platform "$PLATFORMS" --no-pub)
if [ "$PERF_MODE" = "fast" ]; then
  FLAGS+=(--no-tree-shake-icons)
fi

ok=0
for attempt in 1 2 3; do
  echo "▶ flutter build apk ${FLAGS[*]} (percobaan $attempt)"
  if flutter build apk "${FLAGS[@]}" 2>&1 | tee "$BUILD_LOG"; then
    ok=1; break
  fi
  echo "⚠ Build gagal (percobaan $attempt). Error asli ada di log di atas baris ini." >&2
  if [ "$attempt" -lt 3 ] && is_transient "$BUILD_LOG"; then
    echo "↻ Error jaringan/transient terdeteksi, mencoba ulang..." >&2
    sleep $((attempt * 45))
    (cd android 2>/dev/null && ./gradlew --stop >/dev/null 2>&1) || true
    rm -rf ~/.gradle/daemon 2>/dev/null || true
    flutter clean >/dev/null 2>&1 || true
    flutter pub get
    # flutter clean / pub get bisa menulis ulang file android, normalisasi lagi
    fix_project_gradle_properties "$(pwd)"
  else
    echo "✖ Error bukan jaringan, retry dilewati." >&2
    break
  fi
done
[ "$ok" = 1 ] || { echo "✖ Build gagal" >&2; exit 1; }

APK="$(ls -1 build/app/outputs/flutter-apk/app-*.apk 2>/dev/null | head -n1 || true)"
if [ -z "$APK" ]; then
  echo "✖ APK tidak ditemukan di build/app/outputs/flutter-apk/" >&2
  exit 1
fi
echo "✔ APK: $APK ($(du -h "$APK" | cut -f1))"
write_output "apk_path=$PROJECT_DIR/$APK"
