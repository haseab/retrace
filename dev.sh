#!/bin/bash
# Build the persistent, signed development app. --package-only stages it for transfer.
set -euo pipefail
cd "$(dirname "$0")"
RETRACE_BUILD_PATH="${RETRACE_BUILD_PATH:-$PWD/.build}"
RETRACE_DEV_APP="/Applications/Retrace Dev.app"
if [[ "${1:-}" != "" && "${1:-}" != "--build-only" && "${1:-}" != "--package-only" ]]; then
    echo 'Usage: ./dev.sh [--build-only|--package-only]' >&2
    exit 1
fi
RETRACE_DEV_IDENTITY="${RETRACE_DEV_SIGNING_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Apple Development:/ { print $2; exit }')}"
if [[ -z "$RETRACE_DEV_IDENTITY" ]]; then
    echo 'A certificate-backed development signing identity is required. Set RETRACE_DEV_SIGNING_IDENTITY if needed.' >&2
    exit 1
fi
if [[ -z "${RETRACE_DEV_PROVISIONING_PROFILE:-}" ]]; then
    echo 'Set RETRACE_DEV_PROVISIONING_PROFILE to a matching macOS development profile for iCloud Keychain.' >&2
    exit 1
fi
python3 scripts/keychain_signing.py check --profile "$RETRACE_DEV_PROVISIONING_PROFILE" --bundle-id io.retrace.app.dev --identity "$RETRACE_DEV_IDENTITY"
if [[ "${1:-}" != "--package-only" ]] && lsof -t "$RETRACE_DEV_APP/Contents/MacOS/Retrace Dev" >/dev/null 2>&1; then
    echo 'Quit Retrace Dev before replacing its bundle. Production Retrace can stay open.' >&2
    exit 1
fi
if [[ ! -f Vendors/llamacpp/lib/libllamacpp.a || ! -x Search/Reranker/Runtime/RetraceRerankerHelper ]]; then
    echo 'Prepare the embedding library and packaged Ettin runtime before building Dev (see README).' >&2
    exit 1
fi
swift build -c debug --disable-sandbox --manifest-cache none --jobs "${RETRACE_BUILD_JOBS:-4}" --scratch-path "$RETRACE_BUILD_PATH"
RETRACE_BIN_PATH="$(swift build -c debug --show-bin-path --scratch-path "$RETRACE_BUILD_PATH")"
mkdir -p "$RETRACE_BUILD_PATH"
RETRACE_STAGE="$(mktemp -d "$RETRACE_BUILD_PATH/retrace-dev.XXXXXX")"
trap 'rm -rf "$RETRACE_STAGE"' EXIT
python3 - "$PWD" "$RETRACE_BIN_PATH" "$RETRACE_STAGE" "$RETRACE_BUILD_PATH" <<'PY'
import pathlib, plistlib, re, shutil, subprocess, sys
root, binaries, stage, build_root = map(pathlib.Path, sys.argv[1:])
contents = stage/'Retrace Dev.app'/'Contents'
(contents/'MacOS').mkdir(parents=True)
(contents/'Resources').mkdir()
(contents/'Frameworks').mkdir()
(contents/'Library'/'Helpers').mkdir(parents=True)
(contents/'Library'/'LaunchAgents').mkdir()
shutil.copy2(binaries/'RetraceCLI', contents/'MacOS'/'RetraceCLI')
for name in ['RetraceEmbeddingHelper', 'RetraceCrashRecoveryHelper']:
    shutil.copy2(binaries/name, contents/'Library'/'Helpers'/name)
shutil.copy2(binaries/'Retrace', contents/'MacOS'/'Retrace Dev')
for name in ['Retrace_Retrace.bundle', 'Retrace_Search.bundle']:
    shutil.copytree(binaries/name, contents/'Resources'/name, symlinks=True)
shutil.copy2(root/'THIRD_PARTY_NOTICES.md', contents/'Resources'/'THIRD_PARTY_NOTICES.md')
launch = plistlib.loads((root/'UI/LaunchAgents/io.retrace.app.crash-recovery.plist').read_bytes())
launch['Label'] = 'io.retrace.app.dev.crash-recovery'
launch['MachServices'] = {'io.retrace.app.dev.crash-recovery': True}
(contents/'Library/LaunchAgents/io.retrace.app.dev.crash-recovery.plist').write_bytes(plistlib.dumps(launch))
shutil.copy2(root/'AppIcon.icns', contents/'Resources'/'AppIcon.icns')
framework = next((build_root/'artifacts').rglob('Sparkle.framework'))
shutil.copytree(framework, contents/'Frameworks'/'Sparkle.framework', symlinks=True)
with (root/'UI'/'Info.plist').open('rb') as f: info=plistlib.load(f)
info={k:v for k,v in info.items() if not(isinstance(v,str) and '$(' in v)}
project = (root/'project.yml').read_text()
version = re.search(r'MARKETING_VERSION:\s*"?([^"\s]+)', project).group(1)
build = re.search(r'CURRENT_PROJECT_VERSION:\s*"?([^"\s]+)', project).group(1)
info.update(CFBundleIdentifier='io.retrace.app.dev', CFBundleExecutable='Retrace Dev',
            CFBundleName='Retrace Dev', CFBundleDisplayName='Retrace Dev', CFBundlePackageType='APPL',
            CFBundleShortVersionString=version, CFBundleVersion=build, CFBundleIconFile='AppIcon',
            RetraceIsDevBuild=True, SUEnableAutomaticChecks=False, SUAutomaticallyUpdate=False,
            RetraceGitBranch=subprocess.check_output(['git','branch','--show-current'],text=True).strip(),
            RetraceGitCommit=subprocess.check_output(['git','rev-parse','HEAD'],text=True).strip(),
            RetraceGitCommitFull=subprocess.check_output(['git','rev-parse','HEAD'],text=True).strip(),
            RetraceLocalChangesIncluded=bool(subprocess.check_output(['git','status','--porcelain'],text=True).strip()),
            CFBundleURLTypes=[{'CFBundleURLName':'io.retrace.app.dev','CFBundleURLSchemes':['retrace-dev']}])
with (contents/'Info.plist').open('wb') as f: plistlib.dump(info,f)
PY
install_name_tool -add_rpath @executable_path/../Frameworks "$RETRACE_STAGE/Retrace Dev.app/Contents/MacOS/Retrace Dev"
install_name_tool -add_rpath @executable_path/../Frameworks "$RETRACE_STAGE/Retrace Dev.app/Contents/MacOS/RetraceCLI"
# Hardened runtime requires the bundled framework and its helpers to share
# the app's signing team. Sign nested code before sealing the framework.
RETRACE_SPARKLE="$RETRACE_STAGE/Retrace Dev.app/Contents/Frameworks/Sparkle.framework"
while IFS= read -r -d '' binary; do
    if /usr/bin/file -b "$binary" | /usr/bin/grep -q 'Mach-O'; then
        codesign --force --preserve-metadata=identifier,entitlements --options runtime --timestamp --sign "$RETRACE_DEV_IDENTITY" "$binary"
    fi
done < <(find "$RETRACE_SPARKLE" -type f -print0)
while IFS= read -r -d '' bundle; do
    codesign --force --preserve-metadata=identifier,entitlements --options runtime --timestamp --sign "$RETRACE_DEV_IDENTITY" "$bundle"
done < <(find "$RETRACE_SPARKLE" -depth -type d \( -name '*.app' -o -name '*.xpc' \) -print0)
codesign --force --preserve-metadata=identifier,entitlements --options runtime --timestamp --sign "$RETRACE_DEV_IDENTITY" "$RETRACE_SPARKLE"
scripts/sign_ettin_runtime.sh "$RETRACE_STAGE/Retrace Dev.app/Contents/Resources/Retrace_Search.bundle/Contents/Resources/Reranker/Runtime" "$RETRACE_DEV_IDENTITY"
for helper in "$RETRACE_STAGE/Retrace Dev.app/Contents/Library/Helpers/"* "$RETRACE_STAGE/Retrace Dev.app/Contents/MacOS/RetraceCLI"; do
    codesign --force --sign "$RETRACE_DEV_IDENTITY" "$helper"
done
python3 scripts/dev_app_identity.py sign "$RETRACE_STAGE/Retrace Dev.app" --identity "$RETRACE_DEV_IDENTITY"
if [[ "${1:-}" == "--package-only" ]]; then
    RETRACE_DEV_PACKAGE="$RETRACE_BUILD_PATH/Retrace Dev.app"
    # The build cache owns this disposable staging bundle; installed applications are untouched.
    rm -rf "$RETRACE_DEV_PACKAGE"
    ditto "$RETRACE_STAGE/Retrace Dev.app" "$RETRACE_DEV_PACKAGE"
    python3 scripts/dev_app_identity.py verify "$RETRACE_DEV_PACKAGE"
    echo "Packaged signed development app: $RETRACE_DEV_PACKAGE"
    exit 0
fi
# Replace the bundle rather than merging resources left by older build layouts.
python3 - "$RETRACE_STAGE/Retrace Dev.app" "$RETRACE_DEV_APP" <<'INSTALL'
import pathlib, shutil, subprocess, sys, uuid
source, destination = map(pathlib.Path, sys.argv[1:])
previous = destination.with_name('.retrace-dev-previous-' + uuid.uuid4().hex)
if destination.exists(): destination.rename(previous)
try:
    subprocess.run(['ditto', str(source), str(destination)], check=True)
    subprocess.run(['codesign', '--verify', '--deep', '--strict', str(destination)], check=True)
except BaseException:
    if destination.exists(): shutil.rmtree(destination)
    if previous.exists(): previous.rename(destination)
    raise
else:
    if previous.exists(): shutil.rmtree(previous)
INSTALL
echo "Installed signed development app: $RETRACE_DEV_APP"
if [[ "${1:-}" != "--build-only" ]]; then
    open "$RETRACE_DEV_APP"
fi
