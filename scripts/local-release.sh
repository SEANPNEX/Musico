#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: ./scripts/local-release.sh <version> [options]

Options:
  --bump                  Bump version in Android/Apple/Windows files, commit to main, and push tag v<version>
  --run-ci                Run ./scripts/local-ci.sh before bumping/releasing
  --arm64-only            Build Apple Silicon (arm64) only for macOS DMG (cuts Catalyst build time roughly in half)
  --reuse-apple           Reuse existing Musico/dist/Musico-<version>-macOS.dmg & iOS IPA if present
  --local-windows         Build Windows Portable ZIP & NSIS Setup.exe locally via MusicoWindows/scripts/build-release.sh
  --reuse-windows         Reuse existing MusicoWindows/dist/MusicoWindows-<version>-win-x64-{Setup.exe,portable.zip} if present
  --local-android         Force building Android APKs locally (default: auto when local keystore is present)
  --cloud-android         Force building Android APKs on GitHub Actions instead of locally
  --release-only-android  Skip building MusicoAndroid-<version>-debug.apk for faster releases
  --no-ci-trigger         Do not dispatch release.yml on GitHub Actions (local Apple/Android assets only)
  --no-watch              Do not wait for the GitHub Actions release workflow after dispatching
  --notes-file <path>     Use a custom markdown release notes file
  --allow-dirty           Allow --bump on a dirty working tree (also ignores uncommitted edits check)
  --dry-run               Print planned version bump, release notes, and commands without changing files/git/GitHub
  -h, --help              Show this help
EOF
}

if [[ "$#" -lt 1 ]]; then
  usage >&2
  exit 1
fi

RAW_VERSION=""
DO_BUMP=0
RUN_CI=0
ARM64_ONLY=0
REUSE_APPLE=0
LOCAL_WINDOWS=0
REUSE_WINDOWS=0
ANDROID_MODE="auto"
BUILD_DEBUG_APK=1
NO_CI_TRIGGER=0
WATCH_CI=1
NOTES_FILE=""
ALLOW_DIRTY=0
DRY_RUN=0

while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --bump)                 DO_BUMP=1 ;;
    --run-ci)               RUN_CI=1 ;;
    --arm64-only)           ARM64_ONLY=1 ;;
    --reuse-apple)          REUSE_APPLE=1 ;;
    --local-windows)        LOCAL_WINDOWS=1 ;;
    --reuse-windows)        REUSE_WINDOWS=1 ;;
    --local-android)        ANDROID_MODE="local" ;;
    --cloud-android)        ANDROID_MODE="cloud" ;;
    --release-only-android) BUILD_DEBUG_APK=0 ;;
    --no-ci-trigger)        NO_CI_TRIGGER=1 ;;
    --no-watch)             WATCH_CI=0 ;;
    --allow-dirty)          ALLOW_DIRTY=1 ;;
    --dry-run)              DRY_RUN=1 ;;
    --notes-file)
      shift
      NOTES_FILE="${1:-}"
      if [[ -z "$NOTES_FILE" || ! -f "$NOTES_FILE" ]]; then
        echo "--notes-file requires an existing markdown file" >&2
        exit 1
      fi
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
    *)
      if [[ -z "$RAW_VERSION" ]]; then
        RAW_VERSION="$1"
      else
        echo "Unexpected positional argument: $1" >&2
        usage >&2
        exit 1
      fi
      ;;
  esac
  shift
done

if [[ -z "$RAW_VERSION" ]]; then
  echo "Missing <version> (e.g. 1.2.9)" >&2
  usage >&2
  exit 1
fi

VERSION="${RAW_VERSION#v}"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "Invalid SemVer '$RAW_VERSION' (expected MAJOR.MINOR.PATCH, e.g. 1.2.9)." >&2
  exit 1
fi
TAG="v${VERSION}"

START_EPOCH="$(date +%s)"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STAGE_DIR="$ROOT_DIR/dist/release-${TAG}"
LOG_DIR="$ROOT_DIR/dist/logs-${TAG}"
CHECKSUM_DIR="$ROOT_DIR/dist/checksums-${TAG}"
GENERATED_NOTES_FILE="$ROOT_DIR/dist/release-notes-${TAG}.md"

GRADLE_FILE="$ROOT_DIR/MusicoAndroid/app/build.gradle.kts"
PBXPROJ_FILE="$ROOT_DIR/Musico/Musico.xcodeproj/project.pbxproj"
CSPROJ_FILE="$ROOT_DIR/MusicoWindows/MusicoWindows/MusicoWindows.csproj"

load_env_file_safely() {
  local env_file="$1"
  [[ -f "$env_file" ]] || return 0
  local line key val
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
    line="${line#export }"
    [[ "$line" == *=* ]] || continue
    key="${line%%=*}"
    key="$(printf '%s' "$key" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    val="${line#*=}"
    val="$(printf '%s' "$val" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    if [[ ${#val} -ge 2 ]]; then
      if [[ ( "${val:0:1}" == '"' && "${val: -1}" == '"' ) || ( "${val:0:1}" == "'" && "${val: -1}" == "'" ) ]]; then
        val="${val:1:${#val}-2}"
      fi
    fi
    if [[ -z "${!key+x}" ]]; then
      export "${key}=${val}"
    fi
  done < "$env_file"
}

load_env_file_safely "$HOME/.musico-release.env"
load_env_file_safely "$HOME/.musico-signing/keystore-info.txt"

if [[ -z "${ANDROID_KEYSTORE_PATH:-}" && -n "${KEYSTORE_PATH:-}" ]]; then
  ANDROID_KEYSTORE_PATH="$KEYSTORE_PATH"
fi
if [[ -n "${ANDROID_KEYSTORE_PATH:-}" && "${ANDROID_KEYSTORE_PATH}" == "~/"* ]]; then
  ANDROID_KEYSTORE_PATH="${HOME}/${ANDROID_KEYSTORE_PATH#\~/}"
fi
if [[ -n "${ANDROID_KEYSTORE_PATH:-}" ]]; then
  export ANDROID_KEYSTORE_PATH
fi

has_local_android_signing() {
  [[ -n "${ANDROID_KEYSTORE_PATH:-}" &&
     -f "${ANDROID_KEYSTORE_PATH}" &&
     -n "${ANDROID_KEYSTORE_PASSWORD:-}" &&
     -n "${ANDROID_KEY_ALIAS:-}" &&
     -n "${ANDROID_KEY_PASSWORD:-}" ]]
}

LOCAL_ANDROID=0
if [[ "$ANDROID_MODE" == "local" ]]; then
  LOCAL_ANDROID=1
elif [[ "$ANDROID_MODE" == "cloud" ]]; then
  LOCAL_ANDROID=0
else
  if has_local_android_signing; then
    LOCAL_ANDROID=1
  fi
fi

detect_java_home() {
  if [[ -n "${JAVA_HOME:-}" && -x "${JAVA_HOME}/bin/java" ]]; then
    echo "$JAVA_HOME"
    return 0
  fi
  if [[ -x "/opt/homebrew/opt/openjdk@17/bin/java" ]]; then
    echo "/opt/homebrew/opt/openjdk@17"
    return 0
  fi
  local cellar_jdk
  cellar_jdk="$(find /opt/homebrew/Cellar/openjdk@17 -maxdepth 1 -mindepth 1 -type d 2>/dev/null | sort -V | tail -n1 || true)"
  if [[ -n "$cellar_jdk" && -x "$cellar_jdk/bin/java" ]]; then
    echo "$cellar_jdk"
    return 0
  fi
  /usr/libexec/java_home -v 17 2>/dev/null
}

detect_android_home() {
  if [[ -n "${ANDROID_HOME:-}" && -d "${ANDROID_HOME}" ]]; then
    echo "$ANDROID_HOME"
    return 0
  fi
  if [[ -n "${ANDROID_SDK_ROOT:-}" && -d "${ANDROID_SDK_ROOT}" ]]; then
    echo "$ANDROID_SDK_ROOT"
    return 0
  fi
  if [[ -d "$HOME/Library/Android/sdk" ]]; then
    echo "$HOME/Library/Android/sdk"
    return 0
  fi
  if [[ -d "$HOME/Android/Sdk" ]]; then
    echo "$HOME/Android/Sdk"
    return 0
  fi
  return 0
}

verify_signed_apk_fingerprint() {
  local apk_path="$1"
  local jdk_home="$2"
  local sdk_dir="${ANDROID_SDK_DIR:-}"
  local keytool_bin="${jdk_home}/bin/keytool"
  if [[ ! -x "$keytool_bin" ]]; then
    keytool_bin="$(command -v keytool || true)"
  fi
  if [[ -z "$keytool_bin" ]]; then
    echo "keytool not found; cannot verify APK signing certificate." >&2
    return 1
  fi

  local apksigner_bin=""
  if [[ -n "$sdk_dir" && -d "$sdk_dir/build-tools" ]]; then
    apksigner_bin="$(ls -1 "$sdk_dir/build-tools/"*/apksigner 2>/dev/null | sort -V | tail -n1 || true)"
  fi
  if [[ -z "$apksigner_bin" ]]; then
    apksigner_bin="$(command -v apksigner || true)"
  fi

  local apk_sha keystore_sha
  if [[ -n "$apksigner_bin" && -x "$apksigner_bin" ]]; then
    apk_sha="$(JAVA_HOME="$jdk_home" PATH="${jdk_home}/bin:${PATH}" "$apksigner_bin" verify --print-certs "$apk_path" | grep -m1 'SHA-256 digest:' | sed 's/.*SHA-256 digest:[[:space:]]*//;s/[[:space:]]*$//' | tr -d ':' | tr '[:upper:]' '[:lower:]')"
  else
    apk_sha="$("$keytool_bin" -printcert -jarfile "$apk_path" | grep -m1 'SHA256:' | sed 's/.*SHA256:[[:space:]]*//;s/[[:space:]]*$//' | tr -d ':' | tr '[:upper:]' '[:lower:]' || true)"
  fi
  keystore_sha="$("$keytool_bin" -list -keystore "$ANDROID_KEYSTORE_PATH" -storepass "$ANDROID_KEYSTORE_PASSWORD" -alias "$ANDROID_KEY_ALIAS" | grep -m1 'SHA-256' | sed 's/.*):[[:space:]]*//;s/[[:space:]]*$//' | tr -d ':' | tr '[:upper:]' '[:lower:]')"

  if [[ -z "$apk_sha" || -z "$keystore_sha" || "$apk_sha" != "$keystore_sha" ]]; then
    echo "Android release APK signing certificate mismatch (apk='$apk_sha', expected='$keystore_sha')." >&2
    return 1
  fi
  echo "==> [Android] Verified release APK signature (SHA-256 ${apk_sha})."
}

generate_release_notes() {
  local out_path="$1"
  local prev_tag
  prev_tag="$(git -C "$ROOT_DIR" tag -l 'v*' --sort=-v:refname | grep -Fxv "$TAG" | head -n1 || true)"

  local changelog=""
  if [[ -n "$prev_tag" ]]; then
    changelog="$(git -C "$ROOT_DIR" log "${prev_tag}..HEAD" --pretty=format:'- %s (%h)' | grep -vE '^- chore\(release\): ' || true)"
  else
    changelog="$(git -C "$ROOT_DIR" log -n 15 --pretty=format:'- %s (%h)' | grep -vE '^- chore\(release\): ' || true)"
  fi

  local apk_line
  if [[ "$BUILD_DEBUG_APK" -eq 1 ]]; then
    apk_line="- **Android (API 26+)**: \`MusicoAndroid-${VERSION}-release.apk\` & \`MusicoAndroid-${VERSION}-debug.apk\`"
  else
    apk_line="- **Android (API 26+)**: \`MusicoAndroid-${VERSION}-release.apk\`"
  fi

  {
    echo "## Musico ${TAG}"
    echo ""
    echo "Unified release across **Windows 10/11**, **Android**, **macOS**, and **iOS**."
    if [[ -n "$changelog" ]]; then
      echo ""
      if [[ -n "$prev_tag" ]]; then
        echo "### What's New (since ${prev_tag})"
      else
        echo "### What's New"
      fi
      echo "$changelog"
    fi
    echo ""
    echo "### Downloads"
    echo "- **Windows 10/11 Installer**: \`MusicoWindows-${VERSION}-win-x64-Setup.exe\` (self-contained x64, Start Menu & uninstaller)"
    echo "- **Windows 10/11 Portable**: \`MusicoWindows-${VERSION}-win-x64-portable.zip\` (self-contained single-file EXE + \`portable.txt\` using \`.\Data\\\`)"
    echo "${apk_line}"
    echo "- **macOS (Catalyst)**: \`Musico-${VERSION}-macOS.dmg\` (ad-hoc signed disk image with \`Applications\` drag-install shortcut)"
    echo "- **iOS (17+)**: \`Musico-${VERSION}-iOS-unsigned.ipa\` (unsigned IPA for sideloading via AltStore, SideStore, Sideloadly, or Xcode)"
    echo ""
    echo "Checksums are included in \`SHA256SUMS.txt\`."
  } > "$out_path"
}

perform_bump_check_and_apply() {
  local dry_run="$1"
  python3 - "$VERSION" "$dry_run" "$GRADLE_FILE" "$PBXPROJ_FILE" "$CSPROJ_FILE" <<'PY'
import re, sys

new_version = sys.argv[1]
dry_run = sys.argv[2] == "1"
gradle_path, pbxproj_path, csproj_path = sys.argv[3:6]

def read_text(p):
    with open(p, "r", encoding="utf-8") as f:
        return f.read()

def write_text(p, s):
    with open(p, "w", encoding="utf-8") as f:
        f.write(s)

# 1. Android build.gradle.kts
gradle_src = read_text(gradle_path)
vc_match = re.search(r'(\bversionCode\s*=\s*)(\d+)', gradle_src)
vn_match = re.search(r'(\bversionName\s*=\s*")([^"]+)(")', gradle_src)
if not vc_match or not vn_match:
    sys.exit(f"Failed to locate versionCode/versionName in {gradle_path}")
old_vc = int(vc_match.group(2))
new_vc = old_vc + 1
old_vn = vn_match.group(2)
gradle_new = re.sub(r'(\bversionCode\s*=\s*)\d+', rf'\g<1>{new_vc}', gradle_src, count=1)
gradle_new = re.sub(r'(\bversionName\s*=\s*")[^"]+(")', rf'\g<1>{new_version}\g<2>', gradle_new, count=1)

# 2. Apple project.pbxproj
pbx_src = read_text(pbxproj_path)
cpv_matches = re.findall(r'\bCURRENT_PROJECT_VERSION\s*=\s*(\d+);', pbx_src)
mv_matches = re.findall(r'\bMARKETING_VERSION\s*=\s*([^;]+);', pbx_src)
if not cpv_matches or not mv_matches:
    sys.exit(f"Failed to locate CURRENT_PROJECT_VERSION/MARKETING_VERSION in {pbxproj_path}")
old_cpv = int(cpv_matches[0])
new_cpv = old_cpv + 1
old_mv = mv_matches[0]
pbx_new = re.sub(r'(\bCURRENT_PROJECT_VERSION\s*=\s*)\d+;', rf'\g<1>{new_cpv};', pbx_src)
pbx_new = re.sub(r'(\bMARKETING_VERSION\s*=\s*)[^;]+;', rf'\g<1>{new_version};', pbx_new)

# 3. Windows .csproj
cs_src = read_text(csproj_path)
v_match = re.search(r'<Version>([^<]+)</Version>', cs_src)
av_match = re.search(r'<AssemblyVersion>([^<]+)</AssemblyVersion>', cs_src)
fv_match = re.search(r'<FileVersion>([^<]+)</FileVersion>', cs_src)
if not (v_match and av_match and fv_match):
    sys.exit(f"Failed to locate Version/AssemblyVersion/FileVersion in {csproj_path}")
old_win_v = v_match.group(1)
new_win_asm = f"{new_version}.0"
cs_new = re.sub(r'(<Version>)[^<]+(</Version>)', rf'\g<1>{new_version}\g<2>', cs_src, count=1)
cs_new = re.sub(r'(<AssemblyVersion>)[^<]+(</AssemblyVersion>)', rf'\g<1>{new_win_asm}\g<2>', cs_new, count=1)
cs_new = re.sub(r'(<FileVersion>)[^<]+(</FileVersion>)', rf'\g<1>{new_win_asm}\g<2>', cs_new, count=1)

print(f"  Android : versionCode {old_vc} -> {new_vc}, versionName {old_vn} -> {new_version}")
print(f"  Apple   : CURRENT_PROJECT_VERSION {old_cpv} -> {new_cpv}, MARKETING_VERSION {old_mv} -> {new_version}")
print(f"  Windows : Version {old_win_v} -> {new_version}, Assembly/FileVersion -> {new_win_asm}")

if not dry_run:
    write_text(gradle_path, gradle_new)
    write_text(pbxproj_path, pbx_new)
    write_text(csproj_path, cs_new)
PY
}

regenerate_release_checksums() {
  local tag="$1"
  local sums_dir="$2"
  mkdir -p "$sums_dir"
  gh release view "$tag" --json tagName,name,body,isDraft,isPrerelease,url,publishedAt,assets > "$sums_dir/release-meta.json"
  python3 - "$sums_dir/release-meta.json" "$sums_dir/SHA256SUMS.txt" <<'PY'
import json, sys
meta_path, out_path = sys.argv[1], sys.argv[2]
with open(meta_path, "r", encoding="utf-8") as f:
    assets = json.load(f).get("assets", [])
lines = []
for asset in sorted(assets, key=lambda a: a.get("name", "")):
    name = asset.get("name", "")
    if not name or name in ("SHA256SUMS.txt", "release.json"):
        continue
    digest = (asset.get("digest") or "").strip()
    if digest.startswith("sha256:"):
        lines.append(f"{digest.split(':', 1)[1]}  {name}\n")
with open(out_path, "w", encoding="utf-8") as out:
    out.writelines(lines)
PY
  if [[ -s "$sums_dir/SHA256SUMS.txt" ]]; then
    gh release upload "$tag" "$sums_dir/SHA256SUMS.txt" --clobber
  fi
  python3 - "$sums_dir/release-meta.json" "$sums_dir/SHA256SUMS.txt" "$sums_dir/release.json" <<'PY'
import json, os, sys
meta_path, sums_path, out_path = sys.argv[1], sys.argv[2], sys.argv[3]
with open(meta_path, "r", encoding="utf-8") as f:
    meta = json.load(f)
tag_name = meta.get("tagName") or ""
html_url = meta.get("url") or ""
download_base = html_url.replace("/releases/tag/", "/releases/download/") if "/releases/tag/" in html_url else ""
assets = []
seen = set()
for asset in sorted(meta.get("assets", []), key=lambda a: a.get("name", "")):
    name = (asset.get("name") or "").strip()
    url = (asset.get("url") or "").strip()
    if not name or not url or name == "release.json":
        continue
    seen.add(name)
    assets.append({
        "name": name,
        "browser_download_url": url,
        "size": int(asset.get("size") or 0),
    })
if os.path.isfile(sums_path) and os.path.getsize(sums_path) > 0:
    sums_size = os.path.getsize(sums_path)
    if "SHA256SUMS.txt" in seen:
        for item in assets:
            if item["name"] == "SHA256SUMS.txt":
                item["size"] = sums_size
                break
    elif download_base:
        assets.append({
            "name": "SHA256SUMS.txt",
            "browser_download_url": f"{download_base}/SHA256SUMS.txt",
            "size": sums_size,
        })
assets.sort(key=lambda a: a["name"])
manifest = {
    "tag_name": tag_name,
    "name": meta.get("name") or tag_name,
    "body": meta.get("body") or "",
    "draft": bool(meta.get("isDraft", False)),
    "prerelease": bool(meta.get("isPrerelease", False)),
    "html_url": html_url,
    "published_at": meta.get("publishedAt") or "",
    "assets": assets,
}
with open(out_path, "w", encoding="utf-8") as out:
    json.dump(manifest, out, ensure_ascii=False, indent=2)
    out.write("\n")
PY
  if [[ -s "$sums_dir/release.json" ]]; then
    gh release upload "$tag" "$sums_dir/release.json" --clobber
  fi
}

if [[ "$RUN_CI" -eq 1 && "$DRY_RUN" -eq 0 ]]; then
  echo "==> Running local CI before release..."
  "$ROOT_DIR/scripts/local-ci.sh"
fi

if [[ "$DO_BUMP" -eq 1 ]]; then
  if [[ "$DRY_RUN" -eq 0 && "$ALLOW_DIRTY" -eq 0 ]]; then
    BRANCH="$(git -C "$ROOT_DIR" rev-parse --abbrev-ref HEAD)"
    if [[ "$BRANCH" != "main" ]]; then
      echo "--bump requires being on branch 'main' (currently on '$BRANCH')." >&2
      exit 1
    fi
    if [[ -n "$(git -C "$ROOT_DIR" status --porcelain)" ]]; then
      echo "Working tree has uncommitted changes. Commit/stash them or pass --allow-dirty." >&2
      exit 1
    fi
  fi

  if git -C "$ROOT_DIR" rev-parse -q --verify "refs/tags/${TAG}" >/dev/null; then
    echo "Tag ${TAG} already exists locally." >&2
    exit 1
  fi
  if git -C "$ROOT_DIR" ls-remote --tags origin "refs/tags/${TAG}" | grep -q "$TAG"; then
    echo "Tag ${TAG} already exists on origin." >&2
    exit 1
  fi

  echo "==> Version bump plan for ${TAG}:"
  perform_bump_check_and_apply "$DRY_RUN"
fi

mkdir -p "$ROOT_DIR/dist"
NOTES_TO_USE="$NOTES_FILE"
if [[ -z "$NOTES_TO_USE" ]]; then
  generate_release_notes "$GENERATED_NOTES_FILE"
  NOTES_TO_USE="$GENERATED_NOTES_FILE"
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo ""
  echo "==> [Dry Run] Release notes preview (${NOTES_TO_USE}):"
  cat "$NOTES_TO_USE"
  echo ""
  echo "==> [Dry Run] Planned actions:"
  [[ "$DO_BUMP" -eq 1 ]] && echo "  1. Commit version bump to main, tag ${TAG}, and push main + ${TAG}."
  echo "  2. Create/update GitHub release ${TAG} cleanly up front."
  if [[ "$NO_CI_TRIGGER" -eq 0 && ! ( "$LOCAL_WINDOWS" -eq 1 && "$LOCAL_ANDROID" -eq 1 ) ]]; then
    echo "  3. Dispatch release.yml (tag=${TAG}, build_windows=$((1 - LOCAL_WINDOWS)), build_android=$((1 - LOCAL_ANDROID)), build_debug_apk=${BUILD_DEBUG_APK}, include_apple=false, direct_upload=true)."
  else
    echo "  3. Skip GitHub Actions CI dispatch (local-only build)."
  fi
  echo "  4. On this Mac, build/reuse Apple DMG/IPA (arm64_only=${ARM64_ONLY}, reuse=${REUSE_APPLE}), Android APKs (local=${LOCAL_ANDROID}), and Windows EXE/ZIP (local=${LOCAL_WINDOWS}, reuse=${REUSE_WINDOWS}), then upload directly to ${TAG}."
  [[ "$NO_CI_TRIGGER" -eq 0 && "$WATCH_CI" -eq 1 && ! ( "$LOCAL_WINDOWS" -eq 1 && "$LOCAL_ANDROID" -eq 1 ) ]] && echo "  5. Wait for GitHub Actions direct upload and finalize SHA256SUMS.txt + release.json."
  rm -f "$GENERATED_NOTES_FILE"
  exit 0
fi

rm -rf "$STAGE_DIR" "$LOG_DIR" "$CHECKSUM_DIR"
mkdir -p "$STAGE_DIR" "$LOG_DIR"

if [[ "$DO_BUMP" -eq 1 ]]; then
  echo "==> Committing version bump, tagging ${TAG}, and pushing..."
  git -C "$ROOT_DIR" add "$GRADLE_FILE" "$PBXPROJ_FILE" "$CSPROJ_FILE"
  git -C "$ROOT_DIR" commit -m "chore(release): bump version to ${VERSION}"
  git -C "$ROOT_DIR" tag -a "$TAG" -m "Release ${TAG}"
  git -C "$ROOT_DIR" push origin main "$TAG"
fi

# Create/update GitHub Release BEFORE dispatching release.yml so Windows CI can direct-upload immediately.
echo "==> [GitHub] Preparing release ${TAG}..."
(
  cd "$ROOT_DIR"
  if gh release view "$TAG" >/dev/null 2>&1; then
    gh release edit "$TAG" --title "Musico ${TAG}" --notes-file "$NOTES_TO_USE" --latest
  else
    gh release create "$TAG" --title "Musico ${TAG}" --notes-file "$NOTES_TO_USE" --latest
  fi
)

# Dispatch minimal Windows (+ optional Android) CI BEFORE starting local builds so cloud & Mac run in parallel.
CI_RUN_ID=""
if [[ "$NO_CI_TRIGGER" -eq 0 && ! ( "$LOCAL_WINDOWS" -eq 1 && "$LOCAL_ANDROID" -eq 1 ) ]]; then
  BUILD_WINDOWS_FLAG="true"
  if [[ "$LOCAL_WINDOWS" -eq 1 ]]; then
    BUILD_WINDOWS_FLAG="false"
  fi
  BUILD_ANDROID_FLAG="true"
  if [[ "$LOCAL_ANDROID" -eq 1 ]]; then
    BUILD_ANDROID_FLAG="false"
  fi
  DEBUG_APK_FLAG="true"
  if [[ "$BUILD_DEBUG_APK" -eq 0 ]]; then
    DEBUG_APK_FLAG="false"
  fi

  REPO_SLUG="$(cd "$ROOT_DIR" && gh repo view --json nameWithOwner -q .nameWithOwner)"
  PREV_LATEST_RUN_ID="$(gh run list -R "$REPO_SLUG" --workflow=release.yml --limit 1 --json databaseId -q '.[0].databaseId // ""' || true)"
  DISPATCH_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "==> [GitHub Actions] Dispatching release.yml in parallel (tag=${TAG}, build_windows=${BUILD_WINDOWS_FLAG}, build_android=${BUILD_ANDROID_FLAG}, build_debug_apk=${DEBUG_APK_FLAG}, include_apple=false, direct_upload=true)..."
  (
    cd "$ROOT_DIR"
    gh workflow run release.yml --ref main \
      -f tag="$TAG" \
      -f build_windows="$BUILD_WINDOWS_FLAG" \
      -f build_android="$BUILD_ANDROID_FLAG" \
      -f build_debug_apk="$DEBUG_APK_FLAG" \
      -f include_apple=false \
      -f direct_upload=true
  )

  for _ in 1 2 3 4 5; do
    CANDIDATE_ID="$(gh run list -R "$REPO_SLUG" --workflow=release.yml --limit 3 --json databaseId,event,createdAt --jq ".[] | select(.event==\"workflow_dispatch\" and .createdAt >= \"${DISPATCH_UTC}\") | .databaseId" | head -n1 || true)"
    if [[ -n "$CANDIDATE_ID" && "$CANDIDATE_ID" != "$PREV_LATEST_RUN_ID" ]]; then
      CI_RUN_ID="$CANDIDATE_ID"
      echo "==> [GitHub Actions] Running in background: https://github.com/${REPO_SLUG}/actions/runs/${CI_RUN_ID}"
      break
    fi
    sleep 3
  done
fi

# Build Apple (DMG + IPA), Android (signed APK), AND optional Windows (Setup.exe + portable.zip) in parallel locally!
DMG_SRC="$ROOT_DIR/Musico/dist/Musico-${VERSION}-macOS.dmg"
IPA_SRC="$ROOT_DIR/Musico/dist/Musico-${VERSION}-iOS-unsigned.ipa"
WIN_SETUP_SRC="$ROOT_DIR/MusicoWindows/dist/MusicoWindows-${VERSION}-win-x64-Setup.exe"
WIN_PORTABLE_SRC="$ROOT_DIR/MusicoWindows/dist/MusicoWindows-${VERSION}-win-x64-portable.zip"
APPLE_LOG="$LOG_DIR/apple-build.log"
ANDROID_LOG="$LOG_DIR/android-build.log"
WINDOWS_LOG="$LOG_DIR/windows-build.log"
APPLE_PID=""
ANDROID_PID=""
WINDOWS_PID=""
APPLE_RC=0
ANDROID_RC=0
WINDOWS_RC=0

if [[ "$REUSE_APPLE" -eq 1 && -f "$DMG_SRC" && -f "$IPA_SRC" ]]; then
  echo "==> [Apple] Reusing existing ${VERSION} artifacts in Musico/dist/..."
else
  echo "==> [Apple] Building ${VERSION} macOS DMG & unsigned iOS IPA locally (parallel)..."
  (
    cd "$ROOT_DIR/Musico"
    chmod +x scripts/build-release.sh
    if [[ "$ARM64_ONLY" -eq 1 ]]; then
      CATALYST_ARCHS=arm64 ./scripts/build-release.sh "$VERSION"
    else
      ./scripts/build-release.sh "$VERSION"
    fi
  ) >"$APPLE_LOG" 2>&1 &
  APPLE_PID=$!
fi

if [[ "$LOCAL_ANDROID" -eq 1 ]]; then
  if ! has_local_android_signing; then
    echo "WARNING: Local Android keystore env vars missing; release APK will be unsigned unless configured in ~/.musico-signing/keystore-info.txt or ~/.musico-release.env." >&2
  fi
  JAVA_17="$(detect_java_home)"
  ANDROID_SDK_DIR="$(detect_android_home)"
  echo "==> [Android] Building ${VERSION} APKs locally (parallel, signed=$(has_local_android_signing && echo 'yes' || echo 'no'))..."
  (
    cd "$ROOT_DIR/MusicoAndroid"
    export JAVA_HOME="$JAVA_17"
    if [[ -n "$ANDROID_SDK_DIR" ]]; then
      export ANDROID_HOME="$ANDROID_SDK_DIR"
      export ANDROID_SDK_ROOT="$ANDROID_SDK_DIR"
    fi
    chmod +x gradlew
    GRADLE_TASKS="assembleRelease"
    if [[ "$BUILD_DEBUG_APK" -eq 1 ]]; then
      GRADLE_TASKS="assembleDebug assembleRelease"
    fi
    ./gradlew $GRADLE_TASKS --parallel --build-cache --stacktrace
  ) >"$ANDROID_LOG" 2>&1 &
  ANDROID_PID=$!
fi

if [[ "$LOCAL_WINDOWS" -eq 1 ]]; then
  if [[ "$REUSE_WINDOWS" -eq 1 && -s "$WIN_SETUP_SRC" && -s "$WIN_PORTABLE_SRC" ]]; then
    echo "==> [Windows] Reusing existing ${VERSION} artifacts in MusicoWindows/dist/..."
  else
    echo "==> [Windows] Building ${VERSION} Portable ZIP & NSIS Setup.exe locally (parallel)..."
    (
      cd "$ROOT_DIR/MusicoWindows"
      chmod +x scripts/build-release.sh
      ./scripts/build-release.sh "$VERSION"
    ) >"$WINDOWS_LOG" 2>&1 &
    WINDOWS_PID=$!
  fi
fi

if [[ -n "$APPLE_PID" ]]; then
  wait "$APPLE_PID" || APPLE_RC=$?
  if [[ "$APPLE_RC" -ne 0 ]]; then
    echo "Apple local build failed (exit ${APPLE_RC}). Last 80 lines of ${APPLE_LOG}:" >&2
    tail -n 80 "$APPLE_LOG" >&2 || true
    [[ -n "$ANDROID_PID" ]] && wait "$ANDROID_PID" || true
    [[ -n "$WINDOWS_PID" ]] && wait "$WINDOWS_PID" || true
    exit "$APPLE_RC"
  fi
  echo "==> [Apple] Local build succeeded."
fi
cp "$DMG_SRC" "$IPA_SRC" "$STAGE_DIR/"

if [[ -n "$WINDOWS_PID" ]]; then
  wait "$WINDOWS_PID" || WINDOWS_RC=$?
  if [[ "$WINDOWS_RC" -ne 0 ]]; then
    echo "Windows local build failed (exit ${WINDOWS_RC}). Last 80 lines of ${WINDOWS_LOG}:" >&2
    tail -n 80 "$WINDOWS_LOG" >&2 || true
    [[ -n "$ANDROID_PID" ]] && wait "$ANDROID_PID" || true
    exit "$WINDOWS_RC"
  fi
  echo "==> [Windows] Local build succeeded."
fi
if [[ "$LOCAL_WINDOWS" -eq 1 ]]; then
  cp "$WIN_SETUP_SRC" "$WIN_PORTABLE_SRC" "$STAGE_DIR/"
fi

if [[ -n "$ANDROID_PID" ]]; then
  wait "$ANDROID_PID" || ANDROID_RC=$?
  if [[ "$ANDROID_RC" -ne 0 ]]; then
    echo "Android local build failed (exit ${ANDROID_RC}). Last 80 lines of ${ANDROID_LOG}:" >&2
    tail -n 80 "$ANDROID_LOG" >&2 || true
    exit "$ANDROID_RC"
  fi
  echo "==> [Android] Local build succeeded."
  if [[ "$BUILD_DEBUG_APK" -eq 1 && -f "$ROOT_DIR/MusicoAndroid/app/build/outputs/apk/debug/app-debug.apk" ]]; then
    cp "$ROOT_DIR/MusicoAndroid/app/build/outputs/apk/debug/app-debug.apk" "$STAGE_DIR/MusicoAndroid-${VERSION}-debug.apk"
  fi
  SIGNED_APK="$ROOT_DIR/MusicoAndroid/app/build/outputs/apk/release/app-release.apk"
  UNSIGNED_APK="$ROOT_DIR/MusicoAndroid/app/build/outputs/apk/release/app-release-unsigned.apk"
  if [[ -f "$SIGNED_APK" ]]; then
    if has_local_android_signing; then
      verify_signed_apk_fingerprint "$SIGNED_APK" "$JAVA_17"
    fi
    cp "$SIGNED_APK" "$STAGE_DIR/MusicoAndroid-${VERSION}-release.apk"
  elif has_local_android_signing; then
    echo "ERROR: Expected signed release APK at ${SIGNED_APK}, but none was produced." >&2
    exit 1
  elif [[ -f "$UNSIGNED_APK" ]]; then
    cp "$UNSIGNED_APK" "$STAGE_DIR/MusicoAndroid-${VERSION}-release-unsigned.apk"
    echo "NOTE: Built unsigned release APK (configure ~/.musico-signing/keystore-info.txt for persistent release signing)." >&2
  else
    echo "No Android release APK generated" >&2
    exit 1
  fi
fi

shopt -s nullglob
STAGE_FILES=("$STAGE_DIR"/*)
shopt -u nullglob

echo "==> [GitHub] Uploading ${#STAGE_FILES[@]} local asset(s) to release ${TAG}..."
(
  cd "$ROOT_DIR"
  if [[ "${#STAGE_FILES[@]}" -gt 0 ]]; then
    gh release upload "$TAG" "${STAGE_FILES[@]}" --clobber
  fi
)

if [[ -n "$CI_RUN_ID" && "$WATCH_CI" -eq 1 ]]; then
  echo "==> [GitHub Actions] Waiting for run ${CI_RUN_ID} to finish direct Windows asset upload..."
  while true; do
    RUN_JSON="$(cd "$ROOT_DIR" && gh run view "$CI_RUN_ID" --json status,conclusion 2>/dev/null || true)"
    if [[ -n "$RUN_JSON" ]]; then
      STATUS="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("status",""))' "$RUN_JSON" 2>/dev/null || true)"
      CONCLUSION="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("conclusion",""))' "$RUN_JSON" 2>/dev/null || true)"
      if [[ "$STATUS" == "completed" ]]; then
        echo "==> [GitHub Actions] Run ${CI_RUN_ID} completed with conclusion=${CONCLUSION}."
        if [[ "$CONCLUSION" != "success" ]]; then
          echo "Release workflow failed! Inspect: gh run view ${CI_RUN_ID}" >&2
          exit 1
        fi
        break
      fi
    fi
    sleep 10
  done
fi

echo "==> Finalizing unified SHA256SUMS.txt on ${TAG}..."
(cd "$ROOT_DIR" && regenerate_release_checksums "$TAG" "$CHECKSUM_DIR")

END_EPOCH="$(date +%s)"
ELAPSED="$((END_EPOCH - START_EPOCH))"
echo "==> Release ${TAG} ready in ${ELAPSED}s!"
(cd "$ROOT_DIR" && gh release view "$TAG" --json tagName,url,assets --jq '{tag: .tagName, url: .url, assets: [.assets[] | "\(.name) (\(.size) bytes)"]}')
