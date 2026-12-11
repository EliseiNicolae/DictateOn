#!/bin/bash
# Builds Roger That in Release, signs it with the Developer ID certificate, and publishes it as a
# GitHub release that the in-app updater can install. Run it through `make release`.
#
#   make release                  release the version already in Info.plist
#   make release VERSION=1.6.14   bump Info.plist and the Xcode project to 1.6.14, commit, then release
#   make release DRY_RUN=1        build, sign and verify the archive; publish nothing
#
#   NOTES="..."     replaces the release notes, which the app shows in its update prompt.
#                   By default they are the commit titles since the previous release.
#   NOTARIZE=1      fail when the build cannot be notarized; NOTARIZE=0 skips notarization.
#                   By default it runs when the keychain profile below exists. Create it once with
#                   `xcrun notarytool store-credentials fluidvoice-notary`.
#   NOTARY_PROFILE  that profile's name (default: fluidvoice-notary).

set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="Roger That"
BRANCH="main"
OUT="$PWD/build/release"
PROJECT_FILE="Fluid.xcodeproj/project.pbxproj"
UPDATER_SOURCE="Sources/Fluid/Services/SimpleUpdater.swift"
VERSION="${VERSION:-}"
NOTES="${NOTES:-}"
DRY_RUN="${DRY_RUN:-0}"
NOTARIZE="${NOTARIZE:-auto}"
NOTARY_PROFILE="${NOTARY_PROFILE:-fluidvoice-notary}"

step() { printf '\n==> %s\n' "$*"; }
die() { printf 'release: %s\n' "$*" >&2; exit 1; }

# Stops a release. A dry run publishes nothing, so there it only reports what would stop one.
blocker() {
    [ "$DRY_RUN" = 1 ] || die "$*"
    printf 'release: would stop a real release: %s\n' "$*" >&2
}

plist_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1"; }

# The app only installs updates from the repository named in its updater, so that is where this publishes.
updater_constant() { sed -n "s/.*static let $1 = \"\\(.*\\)\".*/\\1/p" "$UPDATER_SOURCE" | head -1; }

# Xcode copies this binary framework with its symlinks turned into second copies, which neither
# codesign nor Gatekeeper accepts. Put back the standard layout: Versions/Current -> A, and the
# top-level entries -> Versions/Current/<entry>.
normalize_framework() {
    local framework="$1" entry
    [ -d "$framework/Versions/A" ] && [ ! -L "$framework/Versions/A" ] || return 0
    if [ ! -L "$framework/Versions/Current" ]; then
        rm -rf "$framework/Versions/Current"
        ln -s A "$framework/Versions/Current"
    fi
    for entry in "$framework/Versions/A"/*; do
        entry="$(basename "$entry")"
        if [ -e "$framework/$entry" ] && [ ! -L "$framework/$entry" ]; then
            rm -rf "$framework/$entry"
            ln -s "Versions/Current/$entry" "$framework/$entry"
        fi
    done
}

sign() { codesign --force --options runtime --timestamp --sign "$IDENTITY" "$@"; }

make_zip() {
    rm -f "$ZIP"
    ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
}

# Repeats what the in-app updater does with a downloaded release: unzip it, then require the
# Developer ID signature of an allowed team and the version named by the tag.
verify_zip() {
    local check="$OUT/verify"
    rm -rf "$check"
    /usr/bin/unzip -q "$ZIP" -d "$check"
    codesign --verify --deep --strict --all-architectures -R="$REQUIREMENT" "$check/$APP_NAME.app" \
        || die "the archived app fails the updater's signature check"
    [ "$(plist_value "$check/$APP_NAME.app/Contents/Info.plist" CFBundleShortVersionString)" = "$VERSION" ] \
        || die "the archived app is not version $VERSION"
    rm -rf "$check"
}

release_notes() {
    if [ -n "$NOTES" ]; then
        printf '%s\n' "$NOTES"
        return
    fi
    local previous range="HEAD" lines
    previous="$(gh release list -R "$SLUG" --exclude-drafts --exclude-pre-releases --limit 1 \
        --json tagName --jq '.[0].tagName // empty')"
    if [ -n "$previous" ]; then
        range="$(gh api "repos/$SLUG/commits/$previous" --jq .sha)..HEAD"
    fi
    lines="$(git log --no-merges --format='%s' "$range" \
        | sed -E 's/^\[[^]]*\] - //' | grep -vE '^release [0-9]' | sed 's/^/- /' || true)"
    printf '%s\n' "${lines:-Maintenance release.}"
}

# --- Checks -------------------------------------------------------------------------------------

step "Checking the checkout, the certificate and GitHub"

OWNER="$(updater_constant owner)"
REPO="$(updater_constant repo)"
[ -n "$OWNER" ] && [ -n "$REPO" ] || die "cannot read the release repository from $UPDATER_SOURCE"
SLUG="$OWNER/$REPO"

IDENTITY_LINE="$(security find-identity -v -p codesigning | grep '"Developer ID Application:' | head -1 || true)"
[ -n "$IDENTITY_LINE" ] || die "no Developer ID Application certificate in the keychain"
IDENTITY="$(awk '{ print $2 }' <<<"$IDENTITY_LINE")"
TEAM="$(sed -E 's/.*\(([A-Z0-9]{10})\)".*/\1/' <<<"$IDENTITY_LINE")"
grep -q "\"$TEAM\"" "$UPDATER_SOURCE" \
    || die "team $TEAM is not in the updater's allowedTeamIDs, so installed apps would refuse this build"
REQUIREMENT="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$TEAM\""

gh auth status >/dev/null 2>&1 || die "GitHub CLI is not signed in; run: gh auth login"
git remote get-url origin | grep -qiF "$SLUG" \
    || die "origin is not github.com/$SLUG, the repository the app updates from"

[ "$(git rev-parse --abbrev-ref HEAD)" = "$BRANCH" ] || blocker "releases are cut from $BRANCH"
# Untracked files count too: Xcode compiles whatever is in the source folders.
[ -z "$(git status --porcelain)" ] || blocker "the working tree has uncommitted or untracked files"
git fetch --quiet origin "$BRANCH"
git merge-base --is-ancestor "origin/$BRANCH" HEAD || blocker "origin/$BRANCH has commits this checkout lacks; pull first"

CURRENT="$(plist_value Info.plist CFBundleShortVersionString)"
VERSION="${VERSION:-$CURRENT}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "the version must look like 1.6.14, not '$VERSION'"
TAG="v$VERSION"
if gh release view "$TAG" -R "$SLUG" >/dev/null 2>&1 \
    || git ls-remote --exit-code --tags origin "refs/tags/$TAG" >/dev/null 2>&1; then
    blocker "$TAG already exists on github.com/$SLUG; choose the next one with: make release VERSION=x.y.z"
fi

# --- Version bump -------------------------------------------------------------------------------

if [ "$VERSION" != "$CURRENT" ]; then
    [ "$DRY_RUN" != 1 ] || die "a dry run builds the version in Info.plist ($CURRENT); drop VERSION"
    step "Bumping $CURRENT to $VERSION"
    BUILD="$(plist_value Info.plist CFBundleVersion)"
    NEXT_BUILD=$((BUILD + 1))
    sed -i '' \
        -e "/<key>CFBundleShortVersionString<\\/key>/{n;s|<string>.*</string>|<string>$VERSION</string>|;}" \
        -e "/<key>CFBundleVersion<\\/key>/{n;s|<string>.*</string>|<string>$NEXT_BUILD</string>|;}" \
        Info.plist
    sed -i '' -E \
        -e "s/MARKETING_VERSION = \"?${CURRENT//./\\.}\"?;/MARKETING_VERSION = \"$VERSION\";/" \
        -e "s/CURRENT_PROJECT_VERSION = $BUILD;/CURRENT_PROJECT_VERSION = $NEXT_BUILD;/" \
        "$PROJECT_FILE"
    [ "$(plist_value Info.plist CFBundleShortVersionString)" = "$VERSION" ] \
        && grep -q "MARKETING_VERSION = \"$VERSION\";" "$PROJECT_FILE" \
        || die "could not write version $VERSION into Info.plist and $PROJECT_FILE"
    git commit --quiet -m "[$BRANCH] - release $VERSION" -- Info.plist "$PROJECT_FILE"
fi

# --- Build --------------------------------------------------------------------------------------

step "Building $APP_NAME $VERSION (Release, universal); this takes a few minutes"

SOURCE_COMMIT="$(git rev-parse HEAD)"
DERIVED_DATA="$OUT/DerivedData"
BUILT="$DERIVED_DATA/Build/Products/Release/$APP_NAME.app"
LOG="$OUT/xcodebuild.log"
mkdir -p "$OUT"
# Compiled code is reused between releases, but the bundle is put together again each time so
# that a resource deleted from the project cannot linger in it.
rm -rf "$BUILT"
# Built ad-hoc and signed below: the project's own team has no certificate on this Mac.
xcodebuild -project Fluid.xcodeproj -scheme Fluid -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$DERIVED_DATA" build \
    CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
    CODE_SIGNING_REQUIRED=YES CODE_SIGNING_ALLOWED=YES >"$LOG" 2>&1 \
    || { tail -40 "$LOG" >&2; die "xcodebuild failed; full log: $LOG"; }
[ -d "$BUILT" ] || die "the build left no app at $BUILT"

# --- Sign ---------------------------------------------------------------------------------------

step "Signing with Developer ID (team $TEAM)"

STAGE="$OUT/stage"
APP="$STAGE/$APP_NAME.app"
ZIP="$OUT/$REPO-$VERSION.zip"
rm -rf "$STAGE"
mkdir -p "$STAGE"
ditto "$BUILT" "$APP"
xattr -cr "$APP"
[ "$(plist_value "$APP/Contents/Info.plist" CFBundleShortVersionString)" = "$VERSION" ] \
    || die "the built app is not version $VERSION"

# The entitlements Xcode gave the build: Fluid.entitlements plus the ones from the target's
# resource-access settings, such as the microphone. get-task-allow is a debugging entitlement
# that notarization rejects.
ENTITLEMENTS="$OUT/entitlements.plist"
codesign -d --entitlements - --xml "$BUILT" 2>/dev/null >"$ENTITLEMENTS"
plutil -convert xml1 "$ENTITLEMENTS"
/usr/libexec/PlistBuddy -c 'Delete :com.apple.security.get-task-allow' "$ENTITLEMENTS" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c 'Print :com.apple.security.device.audio-input' "$ENTITLEMENTS" >/dev/null 2>&1 \
    || die "the built app has no microphone entitlement"

for framework in "$APP"/Contents/Frameworks/*.framework; do
    normalize_framework "$framework"
done

# Nested code first, deepest first; the app last, so that its seal covers the rest.
while IFS= read -r nested; do
    sign "$nested"
done < <(find "$APP/Contents" -depth \( -type f -name '*.dylib' -o -type d \( -name '*.framework' -o -name '*.xpc' -o -name '*.appex' \) \))
sign --entitlements "$ENTITLEMENTS" "$APP"

make_zip

# --- Notarize -----------------------------------------------------------------------------------

NOTARIZED=0
if [ "$NOTARIZE" != 0 ]; then
    if xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
        step "Notarizing with Apple; this takes a few minutes"
        xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait | tee "$OUT/notarytool.log"
        grep -q 'status: Accepted' "$OUT/notarytool.log" \
            || die "Apple did not accept the build; read why with: xcrun notarytool log <submission id> --keychain-profile $NOTARY_PROFILE"
        xcrun stapler staple "$APP"
        make_zip
        spctl --assess --type execute "$APP" || die "Gatekeeper rejects the notarized app"
        NOTARIZED=1
    elif [ "$NOTARIZE" = 1 ]; then
        die "no usable notary profile '$NOTARY_PROFILE'; create it with: xcrun notarytool store-credentials $NOTARY_PROFILE"
    fi
fi

step "Verifying the archive the way the updater will"
verify_zip
echo "$ZIP ($(du -h "$ZIP" | cut -f1 | tr -d ' '), $(lipo -archs "$APP/Contents/MacOS/$APP_NAME"))"

if [ "$NOTARIZED" = 0 ]; then
    cat >&2 <<EOF

release: this build is signed but NOT notarized. The in-app update installs it, but a Mac that
downloads the zip in a browser refuses to open the app until the user allows it in
System Settings > Privacy & Security. To notarize every release, run this once:
  xcrun notarytool store-credentials $NOTARY_PROFILE --team-id $TEAM
EOF
fi

# --- Publish ------------------------------------------------------------------------------------

if [ "$DRY_RUN" = 1 ]; then
    step "Dry run: nothing was pushed or published"
    exit 0
fi

step "Publishing $TAG to github.com/$SLUG"

[ "$(git rev-parse HEAD)" = "$SOURCE_COMMIT" ] && [ -z "$(git status --porcelain)" ] \
    || die "the checkout changed while building, so the archive no longer matches it; run make release again"
git push --quiet origin "HEAD:$BRANCH"
release_notes >"$OUT/notes.md"
gh release create "$TAG" "$ZIP" -R "$SLUG" --target "$SOURCE_COMMIT" \
    --title "$APP_NAME $VERSION" --notes-file "$OUT/notes.md"
