#!/bin/bash
set -euo pipefail

# Local release script for Typing Stats.
#
# Split-trust release model:
#   1. Remote (GitHub Actions, zero secrets): compiles the unsigned app bundle
#      for a signed v* tag, records Sigstore build provenance, and uploads
#      `typing-stats-unsigned-vX.Y.Z` as a workflow artifact.
#   2. Local (this script): downloads and verifies that artifact, signs the app
#      with your local Keychain Developer ID certificate, notarizes and staples
#      via your local notarytool Keychain profile, Sparkle-signs the zip and
#      appcast.xml from your local Keychain, publishes the GitHub Release, and
#      opens a signed PR updating Casks/typing-stats.rb and bridge appcast.xml.
#
# Safe to commit: contains zero secrets or machine-specific paths.
#
# Usage:
#   ./release.sh <version|vX.Y.Z> [--run-id <id>] [--dry-run] [--skip-pr]
#
# Optional environment overrides:
#   REPO               GitHub owner/repo (default: auto-detected via gh)
#   SIGNING_IDENTITY   Codesign identity name or 40-char SHA-1
#                      (default: "Developer ID Application: Guillermo Rauch (DD5LU2JV6J)")
#   NOTARY_PROFILE     xcrun notarytool Keychain profile (default: "typing-stats-notary")
#   NOTARY_KEYCHAIN    Keychain path for notarytool (default: "$HOME/Library/Keychains/login.keychain-db")

SPARKLE_VERSION="2.10.1"
SPARKLE_SHA256="1a856d2a9edb8e628de88121d7be04cf0e2167f8641650b78fca00b14244cf27"
WORKFLOW_FILE="release.yml"

usage() {
    cat <<'EOF'
Usage: ./release.sh <version|vX.Y.Z> [--run-id <id>] [--dry-run] [--skip-pr]

Options:
  --run-id <id>   Use a specific GitHub Actions workflow run ID
  --dry-run       Download, verify, sign, notarize, staple, and Sparkle-sign locally
                  without creating the GitHub Release or opening the PR
  --skip-pr       Create the GitHub Release but do not open the cask/appcast PR
  -h, --help      Show this help message

Environment overrides:
  REPO               GitHub owner/repo (auto-detected from git/gh)
  SIGNING_IDENTITY   Developer ID Application identity name or SHA-1
  NOTARY_PROFILE     notarytool keychain profile (default: typing-stats-notary)
  NOTARY_KEYCHAIN    keychain file path (default: $HOME/Library/Keychains/login.keychain-db)
EOF
}

VERSION_ARG=""
RUN_ID=""
DRY_RUN=false
SKIP_PR=false

while [ $# -gt 0 ]; do
    case "$1" in
        --run-id)
            if [ $# -lt 2 ]; then
                echo "Error: --run-id requires a value" >&2
                exit 1
            fi
            RUN_ID="$2"
            shift 2
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --skip-pr)
            SKIP_PR=true
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        -*)
            echo "Error: unknown option: $1" >&2
            usage >&2
            exit 1
            ;;
        *)
            if [ -n "$VERSION_ARG" ]; then
                echo "Error: unexpected extra argument: $1" >&2
                usage >&2
                exit 1
            fi
            VERSION_ARG="$1"
            shift
            ;;
    esac
done

if [ -z "$VERSION_ARG" ]; then
    usage >&2
    exit 1
fi

VERSION="${VERSION_ARG#v}"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Error: invalid version '$VERSION_ARG' (expected numeric X.Y.Z or vX.Y.Z; prerelease suffixes are unsupported)" >&2
    exit 1
fi
TAG="v${VERSION}"
ARTIFACT_NAME="typing-stats-unsigned-${TAG}"

if [ "$(uname -s)" != "Darwin" ]; then
    echo "Error: release.sh must be run on macOS (needs codesign, notarytool, Keychain)" >&2
    exit 1
fi

for cmd in gh jq codesign xcrun ditto shasum swift curl tar base64 python3 security spctl; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "Error: required tool '$cmd' not found in PATH" >&2
        exit 1
    fi
done

if [ ! -x /usr/libexec/PlistBuddy ]; then
    echo "Error: /usr/libexec/PlistBuddy not found" >&2
    exit 1
fi

REPO="${REPO:-$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || echo "rauchg/typing-stats")}"
SIGNING_IDENTITY="${SIGNING_IDENTITY:-Developer ID Application: Guillermo Rauch (DD5LU2JV6J)}"
NOTARY_PROFILE="${NOTARY_PROFILE:-typing-stats-notary}"
NOTARY_KEYCHAIN="${NOTARY_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"

echo "=== Release Preflight ==="
echo "Repo:            $REPO"
echo "Tag / Version:   $TAG ($VERSION)"
echo "Notary profile:  $NOTARY_PROFILE"
echo "Dry run:         $DRY_RUN"

gh auth status >/dev/null

# Resolve signing identity to an exact 40-char SHA-1 hash from local Keychain.
if [[ "$SIGNING_IDENTITY" =~ ^[0-9A-Fa-f]{40}$ ]]; then
    SIGNING_HASH="$SIGNING_IDENTITY"
else
    SIGNING_HASH=$(security find-identity -v -p codesigning 2>/dev/null \
        | grep -F "$SIGNING_IDENTITY" | head -n 1 | awk '{print $2}' || true)
fi
if [ -z "${SIGNING_HASH:-}" ]; then
    echo "Error: no valid signing identity matching '$SIGNING_IDENTITY' found in Keychain" >&2
    exit 1
fi
echo "Signing hash:    $SIGNING_HASH"

# Verify remote tag exists and resolve annotated tags to the target commit SHA.
TAG_REF_JSON=$(gh api "repos/${REPO}/git/ref/tags/${TAG}" 2>/dev/null || true)
if [ -z "$TAG_REF_JSON" ]; then
    echo "Error: tag '$TAG' does not exist on $REPO." >&2
    echo "Create and push a signed tag first:" >&2
    echo "  git tag -s $TAG -m \"$TAG\" && git push origin $TAG" >&2
    exit 1
fi
REF_TYPE=$(echo "$TAG_REF_JSON" | jq -r '.object.type')
REF_SHA=$(echo "$TAG_REF_JSON" | jq -r '.object.sha')
if [ "$REF_TYPE" = "tag" ]; then
    TAG_COMMIT=$(gh api "repos/${REPO}/git/tags/${REF_SHA}" --jq '.object.sha')
else
    TAG_COMMIT="$REF_SHA"
fi
echo "Tagged commit:   $TAG_COMMIT"

# Verify tagged commit is an ancestor of main.
COMPARE_STATUS=$(gh api "repos/${REPO}/compare/main...${TAG_COMMIT}" --jq '.status')
if [ "$COMPARE_STATUS" != "identical" ] && [ "$COMPARE_STATUS" != "behind" ]; then
    echo "Error: tagged commit $TAG_COMMIT is not an ancestor of main (status: $COMPARE_STATUS)" >&2
    exit 1
fi

if [ "$DRY_RUN" != true ]; then
    if gh release view "$TAG" -R "$REPO" >/dev/null 2>&1; then
        echo "Error: GitHub Release '$TAG' already exists on $REPO" >&2
        exit 1
    fi
fi

# Find the remote build workflow run for this tag/commit.
if [ -z "$RUN_ID" ]; then
    RUN_JSON=$(gh run list -R "$REPO" --workflow "$WORKFLOW_FILE" \
        --json databaseId,headBranch,headSha,status,conclusion,event,createdAt \
        --limit 30)

    # 1. Prefer the newest successful run that already published the exact unexpired artifact.
    for cand in $(echo "$RUN_JSON" | jq -r '
        [.[] | select(.status == "completed" and .conclusion == "success")]
        | sort_by(.createdAt) | reverse | .[].databaseId
    '); do
        if gh api "repos/${REPO}/actions/runs/${cand}/artifacts" \
            | jq -e --arg name "$ARTIFACT_NAME" \
              'any(.artifacts[]; .name == $name and (.expired | not))' >/dev/null 2>&1; then
            RUN_ID="$cand"
            break
        fi
    done

    # 2. Otherwise, if a tag-push run for this exact tag and commit is still running, watch it.
    if [ -z "$RUN_ID" ]; then
        RUN_ID=$(echo "$RUN_JSON" | jq -r --arg tag "$TAG" --arg sha "$TAG_COMMIT" '
            [.[] | select(.status != "completed" and .event == "push" and .headBranch == $tag and .headSha == $sha)]
            | sort_by(.createdAt) | reverse | .[0].databaseId // empty
        ')
    fi
fi

if [ -z "$RUN_ID" ]; then
    echo "Error: no matching '$WORKFLOW_FILE' artifact or active tag-push run found for $TAG ($TAG_COMMIT)." >&2
    echo "If a workflow_dispatch build is currently in progress, pass --run-id <id>, or trigger one with:" >&2
    echo "  gh workflow run $WORKFLOW_FILE -R $REPO -f tag=$TAG" >&2
    exit 1
fi

echo "Workflow run:    $RUN_ID"
RUN_STATUS=$(gh run view "$RUN_ID" -R "$REPO" --json status -q '.status')
if [ "$RUN_STATUS" != "completed" ]; then
    echo "Waiting for remote build run $RUN_ID to finish..."
    gh run watch "$RUN_ID" -R "$REPO" --exit-status
fi
RUN_CONCLUSION=$(gh run view "$RUN_ID" -R "$REPO" --json conclusion -q '.conclusion')
if [ "$RUN_CONCLUSION" != "success" ]; then
    echo "Error: remote build run $RUN_ID finished with conclusion '$RUN_CONCLUSION'" >&2
    exit 1
fi

umask 077
WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/typing-stats-release.XXXXXX")
trap 'rm -rf "$WORKDIR"' EXIT

echo "=== Downloading & Verifying Remote Artifact ==="
mkdir -p "$WORKDIR/artifact" "$WORKDIR/app" "$WORKDIR/release" "$WORKDIR/sparkle"
gh run download "$RUN_ID" -R "$REPO" -n "$ARTIFACT_NAME" -D "$WORKDIR/artifact"

( cd "$WORKDIR/artifact" && shasum -a 256 -c SHA256SUMS.txt )

META_TAG=$(jq -r '.tag' "$WORKDIR/artifact/build-metadata.json")
META_VER=$(jq -r '.version' "$WORKDIR/artifact/build-metadata.json")
META_COMMIT=$(jq -r '.commit' "$WORKDIR/artifact/build-metadata.json")
if [ "$META_TAG" != "$TAG" ] || [ "$META_VER" != "$VERSION" ] || [ "$META_COMMIT" != "$TAG_COMMIT" ]; then
    echo "Error: build-metadata.json mismatch:" >&2
    cat "$WORKDIR/artifact/build-metadata.json" >&2
    exit 1
fi

echo "Verifying Sigstore build provenance attestation..."
gh attestation verify "$WORKDIR/artifact/TypingStats-unsigned.zip" \
    --repo "$REPO" \
    --signer-workflow "${REPO}/.github/workflows/${WORKFLOW_FILE}" \
    --deny-self-hosted-runners

echo "=== Extracting & Verifying App Bundle ==="
ditto -xk "$WORKDIR/artifact/TypingStats-unsigned.zip" "$WORKDIR/app"
APP_BUNDLE="$WORKDIR/app/Typing Stats.app"
if [ ! -d "$APP_BUNDLE" ]; then
    echo "Error: 'Typing Stats.app' missing from artifact" >&2
    exit 1
fi

PLIST_SHORT_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_BUNDLE/Contents/Info.plist")
PLIST_BUILD_VER=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP_BUNDLE/Contents/Info.plist")
PLIST_PUBKEY=$(/usr/libexec/PlistBuddy -c "Print :SUPublicEDKey" "$APP_BUNDLE/Contents/Info.plist")
if [ "$PLIST_SHORT_VER" != "$VERSION" ] || [ "$PLIST_BUILD_VER" != "$VERSION" ]; then
    echo "Error: Info.plist version ($PLIST_SHORT_VER / $PLIST_BUILD_VER) does not match $VERSION" >&2
    exit 1
fi

echo "=== Signing Locally with Developer ID Keychain Identity ==="
CODESIGN_ARGS=(--force --sign "$SIGNING_HASH" --options runtime --timestamp)
SPARKLE_FW="$APP_BUNDLE/Contents/Frameworks/Sparkle.framework"
if [ -d "$SPARKLE_FW" ]; then
    while IFS= read -r -d '' xpc; do
        codesign "${CODESIGN_ARGS[@]}" "$xpc"
    done < <(find "$SPARKLE_FW/Versions/B/XPCServices" -name "*.xpc" -print0)
    if [ -f "$SPARKLE_FW/Versions/B/Autoupdate" ]; then
        codesign "${CODESIGN_ARGS[@]}" "$SPARKLE_FW/Versions/B/Autoupdate"
    fi
    codesign "${CODESIGN_ARGS[@]}" "$SPARKLE_FW/Versions/B/Updater.app"
    codesign "${CODESIGN_ARGS[@]}" "$SPARKLE_FW/Versions/B/Sparkle"
fi
codesign --deep "${CODESIGN_ARGS[@]}" "$APP_BUNDLE"
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

echo "=== Notarizing & Stapling Locally ==="
NOTARIZE_ZIP="$WORKDIR/notarize.zip"
ditto -c -k --keepParent "$APP_BUNDLE" "$NOTARIZE_ZIP"
xcrun notarytool submit "$NOTARIZE_ZIP" \
    --keychain-profile "$NOTARY_PROFILE" \
    --keychain "$NOTARY_KEYCHAIN" \
    --wait
rm -f "$NOTARIZE_ZIP"

xcrun stapler staple "$APP_BUNDLE"
spctl --assess --type execute --verbose=4 "$APP_BUNDLE"

# Create the final release zip AFTER stapling so users receive the stapled ticket.
FINAL_ZIP="$WORKDIR/release/TypingStats.zip"
ditto -c -k --keepParent "$APP_BUNDLE" "$FINAL_ZIP"
ZIP_SHA256=$(shasum -a 256 "$FINAL_ZIP" | awk '{print $1}')
echo "Final TypingStats.zip SHA-256: $ZIP_SHA256"

echo "=== Downloading Verified Sparkle Tools & Signing Update from Keychain ==="
SPARKLE_TAR="$WORKDIR/sparkle/Sparkle-${SPARKLE_VERSION}.tar.xz"
curl -fsSL -o "$SPARKLE_TAR" \
    "https://github.com/sparkle-project/Sparkle/releases/download/${SPARKLE_VERSION}/Sparkle-${SPARKLE_VERSION}.tar.xz"
echo "${SPARKLE_SHA256}  ${SPARKLE_TAR}" | shasum -a 256 -c -
tar -xf "$SPARKLE_TAR" -C "$WORKDIR/sparkle"
SIGN_UPDATE="$WORKDIR/sparkle/bin/sign_update"

# sign_update reads the Ed25519 private key directly from macOS Keychain.
SIGN_OUTPUT=$("$SIGN_UPDATE" "$FINAL_ZIP")
SIGNATURE=$(echo "$SIGN_OUTPUT" | sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p')
LENGTH=$(echo "$SIGN_OUTPUT" | sed -n 's/.*length="\([^"]*\)".*/\1/p')
if [ -z "$SIGNATURE" ] || [ -z "$LENGTH" ]; then
    echo "Error: failed to extract Sparkle signature or length from sign_update output" >&2
    exit 1
fi

VERIFY_SWIFT="$WORKDIR/verify-sparkle.swift"
cat > "$VERIFY_SWIFT" <<'SWIFT'
import Foundation
import CryptoKit

let env = ProcessInfo.processInfo.environment
guard let pubB64 = env["PLIST_PUBKEY"], let pubData = Data(base64Encoded: pubB64),
      let sigB64 = env["SIGNATURE"], let sigData = Data(base64Encoded: sigB64),
      let zipPath = env["FINAL_ZIP"],
      let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData),
      let zipData = try? Data(contentsOf: URL(fileURLWithPath: zipPath)),
      pubKey.isValidSignature(sigData, for: zipData) else {
    fputs("ERROR: Sparkle signature does not match SUPublicEDKey in Info.plist\n", stderr)
    exit(1)
}
print("Verified Sparkle Ed25519 signature against Info.plist SUPublicEDKey.")
SWIFT
SIGNATURE="$SIGNATURE" PLIST_PUBKEY="$PLIST_PUBKEY" FINAL_ZIP="$FINAL_ZIP" swift "$VERIFY_SWIFT"

echo "=== Generating & Signing appcast.xml ==="
APPCAST="$WORKDIR/release/appcast.xml"
PUB_DATE=$(date -u +"%a, %d %b %Y %H:%M:%S +0000")
cat > "$APPCAST" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Typing Stats</title>
    <item>
      <title>Version ${VERSION}</title>
      <sparkle:version>${VERSION}</sparkle:version>
      <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
      <pubDate>${PUB_DATE}</pubDate>
      <enclosure url="https://github.com/${REPO}/releases/download/${TAG}/TypingStats.zip"
                 type="application/octet-stream"
                 length="${LENGTH}"
                 sparkle:edSignature="${SIGNATURE}"/>
    </item>
  </channel>
</rss>
EOF
"$SIGN_UPDATE" "$APPCAST"
"$SIGN_UPDATE" --verify "$APPCAST"

if [ "$DRY_RUN" = true ]; then
    echo ""
    echo "=== DRY RUN COMPLETE ==="
    echo "Signed, notarized, stapled, and Sparkle-verified $TAG successfully."
    echo "TypingStats.zip SHA-256: $ZIP_SHA256"
    echo "No GitHub Release or PR was created (--dry-run)."
    exit 0
fi

echo "=== Publishing GitHub Release $TAG ==="
gh release create "$TAG" "$FINAL_ZIP" "$APPCAST" \
    -R "$REPO" \
    --verify-tag \
    --title "$TAG" \
    --generate-notes

if [ "$SKIP_PR" = true ]; then
    echo "Release $TAG published. Skipping cask/appcast PR (--skip-pr)."
    exit 0
fi

echo "=== Opening Signed PR for Cask & Bridge appcast.xml ==="
HEAD_OID=$(gh api "repos/${REPO}/git/ref/heads/main" --jq .object.sha)
CASK_ORIG="$WORKDIR/typing-stats.rb"
gh api "repos/${REPO}/contents/Casks/typing-stats.rb?ref=main" --jq '.content' | base64 --decode > "$CASK_ORIG"

python3 - "$CASK_ORIG" "$VERSION" "$ZIP_SHA256" <<'PY'
import pathlib, re, sys

path = pathlib.Path(sys.argv[1])
version, sha = sys.argv[2], sys.argv[3]
text = path.read_text()
text_new, n1 = re.subn(r'^(\s*version\s+)"[^"]*"', rf'\1"{version}"', text, count=1, flags=re.M)
text_new, n2 = re.subn(r'^(\s*sha256\s+)"[^"]*"', rf'\1"{sha}"', text_new, count=1, flags=re.M)
if n1 != 1 or n2 != 1:
    raise SystemExit(f"Failed to update Casks/typing-stats.rb (version matches={n1}, sha256 matches={n2})")
path.write_text(text_new)
PY

CASK_B64=$(base64 < "$CASK_ORIG" | tr -d '\n')
APPCAST_B64=$(base64 < "$APPCAST" | tr -d '\n')
BRANCH="release/${TAG}"

gh api --method POST "repos/${REPO}/git/refs" \
    -f ref="refs/heads/${BRANCH}" \
    -f sha="$HEAD_OID" >/dev/null

RESPONSE=$(jq -n \
    --arg repo "$REPO" \
    --arg branch "$BRANCH" \
    --arg oid "$HEAD_OID" \
    --arg msg "Update to ${TAG}" \
    --arg cask "$CASK_B64" \
    --arg appcast "$APPCAST_B64" \
    '{
      query: "mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { oid signature { isValid } } } }",
      variables: {
        input: {
          branch: { repositoryNameWithOwner: $repo, branchName: $branch },
          expectedHeadOid: $oid,
          message: { headline: $msg },
          fileChanges: {
            additions: [
              { path: "Casks/typing-stats.rb", contents: $cask },
              { path: "appcast.xml", contents: $appcast }
            ]
          }
        }
      }
    }' | gh api graphql --input -)

echo "$RESPONSE" | jq -e '.data.createCommitOnBranch.commit.signature.isValid == true' >/dev/null || {
    echo "Error: automated commit signature verification failed: $RESPONSE" >&2
    exit 1
}

PR_URL=$(gh api --method POST "repos/${REPO}/pulls" \
    -f title="Update cask and appcast to ${TAG}" \
    -f head="$BRANCH" \
    -f base="main" \
    -f body="Updates \`Casks/typing-stats.rb\` and \`appcast.xml\` (for legacy <= v0.0.30 installs polling \`raw.githubusercontent.com\`) to ${TAG}." \
    --jq '.html_url')

echo ""
echo "Release published: https://github.com/${REPO}/releases/tag/${TAG}"
echo "Cask & appcast PR: ${PR_URL}"
