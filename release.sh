#!/bin/bash
# Publishes a new version of this fork. Installed copies update themselves from it within about an hour.
#
#   ./release.sh 3.1.3.2 "What changed"    build, sign, tag, push and publish
#   ./release.sh --build 3.1.3.2           only build and sign build/Stats.dmg
#
# Versions are the upstream version plus a fourth number for the fork.
# The app only installs updates signed with the key in .signing. Keep a backup: without it,
# installed copies have to be replaced by hand.
set -euo pipefail
cd "$(dirname "$0")"

PUBLISH=1
if [ "${1:-}" = "--build" ]; then PUBLISH=""; shift; fi
VERSION="${1:?version missing, for example 3.1.3.2}"
NOTES="${2:-}"
REPO="gnehciak/stats"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Version must have four numbers"; exit 1; }
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

if [ -n "$PUBLISH" ]; then
    [ -n "$NOTES" ] || { echo "Say what changed"; exit 1; }
    [ -z "$(git status --porcelain)" ] || { echo "Commit your changes first"; exit 1; }
    if gh release view "v$VERSION" -R "$REPO" >/dev/null 2>&1; then echo "v$VERSION already exists"; exit 1; fi
fi

KC="$PWD/.signing/stats.keychain-db"
if [ ! -f "$KC" ]; then
    [ -z "$PUBLISH" ] || { echo "No signing key in .signing"; exit 1; }
    mkdir -p .signing && chmod 700 .signing
    (
        cd .signing
        printf '%s\n' '[req]' 'distinguished_name=dn' 'x509_extensions=ext' 'prompt=no' '[dn]' 'CN=Stats Fork Signing' \
            '[ext]' 'basicConstraints=critical,CA:false' 'keyUsage=critical,digitalSignature' 'extendedKeyUsage=critical,codeSigning' > cert.cnf
        openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 7300 -config cert.cnf 2>/dev/null
        openssl pkcs12 -export -inkey key.pem -in cert.pem -out id.p12 -passout pass:stats -name "Stats Fork Signing" \
            -macalg sha1 -keypbe PBE-SHA1-3DES -certpbe PBE-SHA1-3DES
        security create-keychain -p stats "$KC"
        security set-keychain-settings "$KC"
        security unlock-keychain -p stats "$KC"
        security import id.p12 -k "$KC" -P stats -T /usr/bin/codesign -A >/dev/null
        security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k stats "$KC" >/dev/null 2>&1
        rm -f id.p12 key.pem cert.cnf
    )
fi
IDENTITY="$(openssl x509 -in .signing/cert.pem -noout -fingerprint -sha1 | cut -d= -f2 | tr -d :)"

/usr/bin/sed -i "" -E "/MARKETING_VERSION = 3\./s/= .*;/= $VERSION;/" Stats.xcodeproj/project.pbxproj

echo "Building $VERSION"
mkdir -p build
xcodebuild -scheme Stats -configuration Release -derivedDataPath build/dd -destination 'generic/platform=macOS' \
    "ARCHS=arm64 x86_64" ONLY_ACTIVE_ARCH=NO CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
    CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO build > build/xcodebuild.log 2>&1 || { grep "error:" build/xcodebuild.log; exit 1; }

rm -rf build/dmg build/Stats.dmg && mkdir -p build/dmg
APP="build/dmg/Stats.app"
ditto build/dd/Build/Products/Release/Stats.app "$APP"

# codesign finds the key only while its keychain is on the search list.
KEYCHAINS=()
while IFS= read -r line; do KEYCHAINS+=("$(echo "$line" | sed 's/^ *"//; s/"$//')"); done < <(security list-keychains -d user)
trap 'security list-keychains -d user -s "${KEYCHAINS[@]}"' EXIT
security list-keychains -d user -s "${KEYCHAINS[@]}" "$KC"
security unlock-keychain -p stats "$KC"
sign() { codesign --force --keychain "$KC" --sign "$IDENTITY" --timestamp=none --preserve-metadata=identifier,entitlements,flags "$1" 2>&1 | grep -v "replacing existing signature" || true; }
# Deepest first, the app itself last.
while IFS= read -r item; do sign "$item"; done < <(find "$APP/Contents" -depth \( -name '*.framework' -o -name '*.appex' -o -name '*.app' -o -name 'eu.exelban.Stats.SMC.Helper' \))
sign "$APP"

codesign --verify --deep --strict "$APP"
codesign -d -r- "$APP" 2>/dev/null | grep -qi "certificate leaf = H\"$IDENTITY\"\|certificate root = H\"$IDENTITY\"" || { echo "The app is not signed with the release key"; exit 1; }
[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")" = "$VERSION" ] || { echo "Wrong version in the app"; exit 1; }

ln -s /Applications build/dmg/Applications
hdiutil create -quiet -volname Stats -srcfolder build/dmg -ov -format UDZO build/Stats.dmg
echo "Packed build/Stats.dmg"
[ -n "$PUBLISH" ] || exit 0

git commit -qam "v$VERSION" --allow-empty
git tag "v$VERSION"
git push -q origin HEAD "v$VERSION"
gh release create "v$VERSION" build/Stats.dmg -R "$REPO" --verify-tag --latest --title "v$VERSION" --notes "$NOTES"
