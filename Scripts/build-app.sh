#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

configuration="${1:-release}"
output="${OUTPUT_DIR:-$PWD/dist}"
identity="${CODE_SIGN_IDENTITY:--}"
if [[ "$identity" != "-" && -n "${OKUT_BUNDLED_MODEL_FILE:-}" ]]; then
    echo "Refusing to distribute a private model configuration." >&2
    exit 1
fi
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$PWD/.build/ModuleCache}"
build_flags=()
if [[ "$configuration" == release ]]; then build_flags=(-debug-info-format none); fi
swift build --disable-sandbox --manifest-cache local -c "$configuration" ${build_flags[@]+"${build_flags[@]}"} --product OKut
binary_dir="$(swift build --disable-sandbox --manifest-cache local -c "$configuration" --show-bin-path)"

if [[ "${UNIVERSAL:-0}" == 1 ]]; then
    other=x86_64
    if [[ "$(uname -m)" == x86_64 ]]; then other=arm64; fi
    cross=(--scratch-path .build/intel --triple "$other-apple-macosx15.0")
    swift build --disable-sandbox --manifest-cache local "${cross[@]}" -c "$configuration" ${build_flags[@]+"${build_flags[@]}"} --product OKut
    cross_dir="$(swift build --disable-sandbox --manifest-cache local "${cross[@]}" -c "$configuration" --show-bin-path)"
fi
stage="$(mktemp -d "$PWD/.build/okut-app.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/OKut.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$output"
# A private build may seed a profile from an explicitly supplied local JSON file.
# Overwrite the resource on unseeded builds too, since ditto merges into the existing app.
if [[ -n "${OKUT_BUNDLED_MODEL_FILE:-}" ]]; then
    install -m 600 "$OKUT_BUNDLED_MODEL_FILE" "$app/Contents/Resources/BundledChatModel.json"
else
    printf 'null\n' > "$app/Contents/Resources/BundledChatModel.json"
fi
cp Resources/Info.plist "$app/Contents/Info.plist"
if [[ "${UNIVERSAL:-0}" == 1 ]]; then
    lipo -create "$binary_dir/OKut" "$cross_dir/OKut" -output "$app/Contents/MacOS/OKut"
else
    cp "$binary_dir/OKut" "$app/Contents/MacOS/OKut"
fi
cp Sources/OKutCore/Resources/TimelineTiming.mov "$app/Contents/Resources/"
cp Sources/OKutCore/Resources/{model_gateway,live_codex,stream_usage,video_chat,project_context,footage}.py "$app/Contents/Resources/"
cp Sources/OKutCore/Resources/{make_ai_video,video_sound,procedural_sfx}.py "$app/Contents/Resources/"
cp Sources/OKutCore/Resources/speech_selection_mcp.py "$app/Contents/Resources/"
cp Sources/OKut/Resources/recognize_speech.py "$app/Contents/Resources/"
cp Sources/OKut/Resources/okut_mcp.py "$app/Contents/Resources/"
cp Sources/OKut/Resources/codex_recording.py "$app/Contents/Resources/"
ditto "视觉生成技能" "$app/Contents/Resources/视觉生成技能"
mkdir -p "$app/Contents/Resources/视觉生成技能/procedural-sfx/scripts"
cp "$app/Contents/Resources/procedural_sfx.py" "$app/Contents/Resources/视觉生成技能/procedural-sfx/scripts/"
swift Scripts/make-icon.swift Resources/OKut.png "$app/Contents/Resources/OKut.icns"
find "$app" -name .DS_Store -delete
if [[ "$identity" == "-" ]]; then
    codesign --force --sign - "$app"
else
    codesign --force --timestamp --options runtime --sign "$identity" "$app"
fi
codesign --verify --deep --strict "$app"
if [[ -e "$output/OKut.app" ]]; then
    mv "$output/OKut.app" "$stage/previous.app"
fi
if ! ditto "$app" "$output/OKut.app"; then
    if [[ -d "$stage/previous.app" ]]; then
        mv "$output/OKut.app" "$stage/incomplete.app" || true
        mv "$stage/previous.app" "$output/OKut.app"
    fi
    exit 1
fi
printf '%s\n' "$output/OKut.app"
