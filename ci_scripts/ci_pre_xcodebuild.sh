#!/bin/bash
set -euo pipefail

echo "=== Xcode Cloud: ci_pre_xcodebuild (Taproom) ==="
echo "Action: ${CI_XCODEBUILD_ACTION:-n/a} | Build Number: ${CI_BUILD_NUMBER:-n/a}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FALLBACK_REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
if [ -n "${CI_PRIMARY_REPOSITORY_PATH:-}" ] && [ -d "${CI_PRIMARY_REPOSITORY_PATH}" ]; then
  if [ -f "${CI_PRIMARY_REPOSITORY_PATH}/Taproom.xcodeproj/project.pbxproj" ] || [ ! -f "${FALLBACK_REPO_ROOT}/Taproom.xcodeproj/project.pbxproj" ]; then
    REPO_ROOT="${CI_PRIMARY_REPOSITORY_PATH}"
  else
    REPO_ROOT="${FALLBACK_REPO_ROOT}"
  fi
else
  REPO_ROOT="${FALLBACK_REPO_ROOT}"
fi
cd "$REPO_ROOT"

case "${CI_XCODEBUILD_ACTION:-}" in
  test-without-building)
    echo "Skipping project.pbxproj updates for action '${CI_XCODEBUILD_ACTION}'."
    exit 0
    ;;
esac

PBX_PATH="${REPO_ROOT}/Taproom.xcodeproj/project.pbxproj"
if [ ! -f "$PBX_PATH" ]; then
  echo "Skipping project.pbxproj update (not present during ${CI_XCODEBUILD_ACTION:-unknown})."
  exit 0
fi

if [ -n "${CI_BUILD_NUMBER:-}" ]; then
  python3 - "$PBX_PATH" "${CI_BUILD_NUMBER}" <<'PY'
import re, sys
from pathlib import Path

pbx = Path(sys.argv[1])
build_num = sys.argv[2]
text = pbx.read_text(encoding="utf-8")
updated, count = re.subn(
    r"(CURRENT_PROJECT_VERSION\s*=\s*)[^;]+(;)",
    rf"\g<1>{build_num}\2",
    text,
)
if count == 0:
    raise SystemExit("ERROR: CURRENT_PROJECT_VERSION not found in project.pbxproj")
pbx.write_text(updated, encoding="utf-8")
print(f"Updated CURRENT_PROJECT_VERSION to {build_num} ({count} occurrences)")
PY
fi

# For Xcode Cloud archive builds (Mac App Store / TestFlight), enforce App Sandbox
# entitlements, -DMAC_APP_STORE (enables Demo Mode fallback without Homebrew), and
# Automatic signing for Apple-managed distribution certificates.
if [ "${CI_XCODEBUILD_ACTION:-}" = "archive" ]; then
  echo "Configuring Taproom Release configuration for Mac App Store archive..."
  cp Resources/Taproom-AppStore.entitlements Resources/Taproom.entitlements
  python3 - "$PBX_PATH" <<'PY'
import re, sys
from pathlib import Path

pbx = Path(sys.argv[1])
text = pbx.read_text(encoding="utf-8")

# 1. Switch Taproom entitlements to App Store sandboxed entitlements
text, ent_count = re.subn(
    r"CODE_SIGN_ENTITLEMENTS\s*=\s*Resources/Taproom\.entitlements;",
    "CODE_SIGN_ENTITLEMENTS = Resources/Taproom-AppStore.entitlements;",
    text,
)

# 2. Target the Release build configuration for PRODUCT_BUNDLE_IDENTIFIER = dev.taproom.app
config_pattern = re.compile(
    r"(isa\s*=\s*XCBuildConfiguration;\s*buildSettings\s*=\s*\{)(.*?)(\n\t\t\t\};\s*name\s*=\s*Release;)",
    re.DOTALL,
)

patched = False
def patch_release(match):
    global patched
    body = match.group(2)
    if "PRODUCT_BUNDLE_IDENTIFIER = dev.taproom.app;" not in body:
        return match.group(0)
    patched = True

    body = re.sub(r"CODE_SIGN_STYLE\s*=\s*Manual;", "CODE_SIGN_STYLE = Automatic;", body)
    body = re.sub(r'CODE_SIGN_IDENTITY\s*=\s*"Developer ID Application";\n\t*', "", body)
    body = re.sub(r"CODE_SIGN_INJECT_BASE_ENTITLEMENTS\s*=\s*NO;\n\t*", "", body)
    body = re.sub(r'OTHER_CODE_SIGN_FLAGS\s*=\s*"--timestamp";\n\t*', "", body)

    if "-DMAC_APP_STORE" not in body:
        if "OTHER_SWIFT_FLAGS" in body:
            body = re.sub(
                r"(OTHER_SWIFT_FLAGS\s*=\s*\()",
                r'\1\n\t\t\t\t\t"-DMAC_APP_STORE",',
                body,
                count=1,
            )
        else:
            body += '\n\t\t\t\tOTHER_SWIFT_FLAGS = (\n\t\t\t\t\t"$(inherited)",\n\t\t\t\t\t"-DMAC_APP_STORE",\n\t\t\t\t);'
    return match.group(1) + body + match.group(3)

text = config_pattern.sub(patch_release, text)
if not patched:
    raise SystemExit("ERROR: Could not locate Taproom Release configuration for dev.taproom.app")

pbx.write_text(text, encoding="utf-8")
print(f"Configured App Store archive: entitlements_updated={ent_count}, -DMAC_APP_STORE=enabled, signing=Automatic")
PY
fi
