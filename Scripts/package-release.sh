#!/bin/bash
# Run with a signed, notarized OKut.app. The DMG and catalog are written to the output folder.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${CODE_SIGN_IDENTITY:?Set the Developer ID Application identity}"
app="${1:-dist/OKut.app}"
output="${OUTPUT_DIR:-$PWD/dist}"
mkdir -p "$output"
codesign --verify --deep --strict "$app"
spctl --assess --type execute "$app"
xcrun stapler validate "$app"
for arch in x86_64 arm64; do
    lipo "$app/Contents/MacOS/OKut" -verify_arch "$arch"
done
[[ "$(cat "$app/Contents/Resources/BundledChatModel.json")" == null ]]
version="$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")"
name="OKut-$version-macOS-Universal.dmg"
stage="$(mktemp -d)"
trap 'rm -rf "$stage"' EXIT
ditto "$app" "$stage/OKut.app"
ln -s /Applications "$stage/Applications"
hdiutil create -volname OKut -srcfolder "$stage" -format UDZO -fs HFS+ "$output/$name"
codesign --force --timestamp --sign "$CODE_SIGN_IDENTITY" "$output/$name"
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
    xcrun notarytool submit "$output/$name" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$output/$name"
fi
codesign --verify --strict "$output/$name"
hdiutil verify "$output/$name"
(cd "$output" && shasum -a 256 "$name" > "$name.sha256")
python3 - "$app/Contents/Info.plist" "$output/$name" <<'PY'
import json, os, pathlib, plistlib, sys
info = plistlib.loads(pathlib.Path(sys.argv[1]).read_bytes())
dmg = pathlib.Path(sys.argv[2])
version = info["CFBundleShortVersionString"]
base = f"https://github.com/OAKunO/OKut/releases/download/v{version}/"
manifest = dict(version=version, build=int(info["CFBundleVersion"]),
                minimumSystemVersion=info["LSMinimumSystemVersion"],
                download=base + dmg.name, bytes=dmg.stat().st_size,
                sha256=pathlib.Path(str(dmg)+".sha256").read_text().split()[0],
                notes=os.environ.get("RELEASE_NOTES", "请查看发布说明。").splitlines())
(dmg.parent/"okut.json").write_text(json.dumps({"macos":manifest},ensure_ascii=False,indent=2)+"\n")
PY
