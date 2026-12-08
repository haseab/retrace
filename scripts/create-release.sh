#!/bin/bash
# =============================================================================
# Retrace Release Script
# =============================================================================
# This script automates the release process:
# 1. Builds the app (Release configuration)
# 2. Exports a Developer ID signed app
# Packaging, notarization, Sparkle signing, and publication follow separately.
#
# Usage: ./scripts/create-release.sh [version]
# Example: ./scripts/create-release.sh 1.0.1
# =============================================================================

set -euo pipefail

run_xcodebuild() {
    if command -v xcbeautify > /dev/null 2>&1; then
        xcodebuild -packageAuthorizationProvider netrc "$@" | xcbeautify
    else
        xcodebuild -packageAuthorizationProvider netrc "$@"
    fi
}

# Configuration
APP_NAME="Retrace"
BUNDLE_ID="io.retrace.app"
BUILD_DIR="build/Release"
RELEASES_DIR="releases"
APPCAST_FILE="appcast.xml"
XCODE_PROJECT_PATH="Retrace.xcodeproj"
DERIVED_DATA_PATH="build/DerivedData"
SWIFTPM_RESOLVED_SOURCE="Package.resolved"
SWIFTPM_RESOLVED_DEST="${XCODE_PROJECT_PATH}/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

sync_swiftpm_resolution() {
    if [ ! -f "$SWIFTPM_RESOLVED_SOURCE" ]; then
        echo -e "${RED}ERROR: Missing ${SWIFTPM_RESOLVED_SOURCE}${NC}"
        exit 1
    fi

    mkdir -p "$(dirname "$SWIFTPM_RESOLVED_DEST")"
    cp "$SWIFTPM_RESOLVED_SOURCE" "$SWIFTPM_RESOLVED_DEST"
}

echo -e "${BLUE}================================================${NC}"
echo -e "${BLUE}  Retrace Release Builder${NC}"
echo -e "${BLUE}================================================${NC}"
echo ""

# Get version from argument; prompt only for interactive terminals.
VERSION="${1:-}"
if [ -z "$VERSION" ]; then
    if [ -t 0 ]; then
        # Try to get from project.yml
        CURRENT_VERSION=$(grep "MARKETING_VERSION" project.yml | head -1 | sed 's/.*"\(.*\)".*/\1/')
        echo -e "Current version in project.yml: ${YELLOW}${CURRENT_VERSION}${NC}"
        read -r -p "Enter new version number (e.g., 1.0.1): " VERSION
    else
        echo -e "${RED}ERROR: Version number is required in non-interactive mode${NC}"
        echo "Usage: ./scripts/create-release.sh <version>"
        exit 2
    fi
fi

if [ -z "$VERSION" ]; then
    echo -e "${RED}ERROR: Version number is required${NC}"
    exit 1
fi

echo ""
echo -e "${GREEN}Building version: ${VERSION}${NC}"
echo ""

# Synchronizable Keychain uses restricted identity entitlements. Validate the
# private profile/certificate before changing version metadata or starting a build.
: "${RETRACE_RELEASE_PROVISIONING_PROFILE:?Set a matching Developer ID macOS provisioning profile}"
: "${RETRACE_RELEASE_SIGNING_IDENTITY:?Set the existing Developer ID signing certificate fingerprint}"
python3 scripts/keychain_signing.py check --profile "$RETRACE_RELEASE_PROVISIONING_PROFILE" --bundle-id "$BUNDLE_ID" --identity "$RETRACE_RELEASE_SIGNING_IDENTITY"
RETRACE_PROFILE_UUID="$(python3 scripts/keychain_signing.py install --profile "$RETRACE_RELEASE_PROVISIONING_PROFILE" --bundle-id "$BUNDLE_ID")"

echo -e "${YELLOW}Preflight: Running sleep API guard...${NC}"
./scripts/check_no_nanoseconds_sleep.sh
echo -e "${GREEN}  Sleep API guard passed${NC}"

# The RetraceEmbeddingHelper target links llama.cpp from Vendors/llamacpp (not tracked by git).
# Built here, before project.yml is touched, so a failed llama.cpp build leaves nothing modified.
echo -e "${YELLOW}Preflight: Building llama.cpp for the semantic search helper...${NC}"
./scripts/build_llama_embedding.sh
echo -e "${GREEN}  llama.cpp ready${NC}"

# Smarter Search must never ship an invitation that requires a developer Python setup.
if [ ! -x "Search/Reranker/Runtime/RetraceRerankerHelper" ] || [ ! -f "Search/Reranker/Runtime/runtime-info.json" ]; then
    echo "ERROR: Prepare the standalone reranker with scripts/build_ettin_runtime.py before releasing."
    exit 1
fi
bash scripts/sign_ettin_runtime.sh "Search/Reranker/Runtime" "Developer ID Application"

# Create releases directory
mkdir -p "$RELEASES_DIR"

# Step 1: Update version in project.yml
echo -e "${YELLOW}Step 1: Updating version in project.yml...${NC}"
sed -i '' "s/MARKETING_VERSION: \".*\"/MARKETING_VERSION: \"${VERSION}\"/" project.yml
echo "  Updated MARKETING_VERSION to ${VERSION}"

# Step 2: Generate Xcode project
echo ""
echo -e "${YELLOW}Step 2: Generating Xcode project...${NC}"
if command -v xcodegen &> /dev/null; then
    xcodegen generate
    sync_swiftpm_resolution
    rm -rf "$DERIVED_DATA_PATH"
    xcodebuild -resolvePackageDependencies -packageAuthorizationProvider netrc \
        -project "$XCODE_PROJECT_PATH" \
        -scheme Retrace \
        -derivedDataPath "$DERIVED_DATA_PATH" \
        -disableAutomaticPackageResolution \
        -onlyUsePackageVersionsFromResolvedFile
    echo "  Xcode project generated"
else
    echo -e "${RED}  ERROR: xcodegen not found. Install with: brew install xcodegen${NC}"
    exit 1
fi

# Step 2.5: Prepare build metadata for Info.plist keys
echo ""
echo -e "${YELLOW}Step 2.5: Preparing build info...${NC}"
BUILD_NUMBER=$(grep 'CURRENT_PROJECT_VERSION' project.yml | head -1 | sed 's/.*"\(.*\)".*/\1/')
GIT_COMMIT=$(git rev-parse --short HEAD 2>/dev/null || echo "unknown")
GIT_COMMIT_FULL=$(git rev-parse HEAD 2>/dev/null || echo "unknown")
GIT_BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "unknown")
BUILD_DATE=$(date -u +"%Y-%m-%d %H:%M:%S UTC")
XCODE_BUILDINFO_ARGS=(
    'OTHER_CFLAGS=$(inherited)'" -ffile-prefix-map=\"$PWD=/usr/src/retrace\""
    'OTHER_CPLUSPLUSFLAGS=$(inherited)'" -ffile-prefix-map=\"$PWD=/usr/src/retrace\""
    "INFOPLIST_KEY_RetraceVersion=${VERSION}"
    "INFOPLIST_KEY_RetraceBuildNumber=${BUILD_NUMBER}"
    "INFOPLIST_KEY_RetraceGitCommit=${GIT_COMMIT}"
    "INFOPLIST_KEY_RetraceGitCommitFull=${GIT_COMMIT_FULL}"
    "INFOPLIST_KEY_RetraceGitBranch=${GIT_BRANCH}"
    "INFOPLIST_KEY_RetraceBuildDate=${BUILD_DATE}"
    "INFOPLIST_KEY_RetraceBuildConfig=release"
    "INFOPLIST_KEY_RetraceIsDevBuild=NO"
    "INFOPLIST_KEY_RetraceForkName="
)

echo "  Prepared v${VERSION} build ${BUILD_NUMBER} commit ${GIT_COMMIT}"

# Step 3: Archive the app
echo ""
echo -e "${YELLOW}Step 3: Archiving...${NC}"
ARCHIVE_PATH="build/${APP_NAME}.xcarchive"
rm -rf "$ARCHIVE_PATH"

run_xcodebuild -project "$XCODE_PROJECT_PATH" \
    -scheme Retrace \
    -configuration Release \
    -archivePath "$ARCHIVE_PATH" \
    -derivedDataPath "$DERIVED_DATA_PATH" \
    -disableAutomaticPackageResolution \
    -onlyUsePackageVersionsFromResolvedFile \
    clean archive \
    "${XCODE_BUILDINFO_ARGS[@]}" \
    PROVISIONING_PROFILE_SPECIFIER="$RETRACE_PROFILE_UUID" \
    CODE_SIGN_IDENTITY="$RETRACE_RELEASE_SIGNING_IDENTITY"

if [ ! -d "$ARCHIVE_PATH" ]; then
    echo -e "${RED}ERROR: Archive failed${NC}"
    exit 1
fi

echo -e "${GREEN}  Archive successful!${NC}"

# Step 4: Export the app
echo ""
echo -e "${YELLOW}Step 4: Exporting...${NC}"

# Create export options plist
EXPORT_OPTIONS_PATH="build/ExportOptions.plist"
python3 - "$RETRACE_RELEASE_PROVISIONING_PROFILE" "$EXPORT_OPTIONS_PATH" <<'EXPORTPLIST'
import pathlib, plistlib, sys
sys.path.insert(0, "scripts")
from keychain_signing import read_profile
profile = read_profile(pathlib.Path(sys.argv[1]))
options = dict(method="developer-id", signingStyle="manual", teamID=profile["TeamIdentifier"][0],
               provisioningProfiles={"io.retrace.app": profile["UUID"]})
pathlib.Path(sys.argv[2]).write_bytes(plistlib.dumps(options))
EXPORTPLIST

EXPORT_PATH="build/Build/Products/Release"
rm -rf "$EXPORT_PATH"
mkdir -p "$EXPORT_PATH"

run_xcodebuild -exportArchive \
    -archivePath "$ARCHIVE_PATH" \
    -exportPath "$EXPORT_PATH" \
    -exportOptionsPlist "$EXPORT_OPTIONS_PATH"

python3 scripts/keychain_signing.py sign --app "$EXPORT_PATH/$APP_NAME.app" --profile "$RETRACE_RELEASE_PROVISIONING_PROFILE" --bundle-id "$BUNDLE_ID" --identity "$RETRACE_RELEASE_SIGNING_IDENTITY"


APP_PATH="$EXPORT_PATH/${APP_NAME}.app"

if [ ! -d "$APP_PATH" ]; then
    echo -e "${RED}ERROR: Export failed - app not found at ${APP_PATH}${NC}"
    exit 1
fi

python3 scripts/check_no_bundled_models.py "$APP_PATH"

echo -e "${GREEN}  Export successful!${NC}"

# Summary
echo ""
echo -e "${GREEN}================================================${NC}"
echo -e "${GREEN}  Release ${VERSION} Built!${NC}"
echo -e "${GREEN}================================================${NC}"
echo ""
echo "  App: ${APP_PATH}"
echo ""
echo -e "${YELLOW}NEXT STEP:${NC}"
echo ""
echo "  Run: ./scripts/create-dmg.sh ${VERSION}"
echo ""
