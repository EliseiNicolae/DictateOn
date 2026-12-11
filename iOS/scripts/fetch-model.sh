#!/bin/bash
# Puts Cohere Transcribe 2 Nano (Core ML) in iOS/Model so the app can carry it. Runs before every build of the app
# and does nothing when the model is already there. It clones the copy the Mac app installed when there is one,
# and otherwise downloads the same archive the Mac app uses (about 403 MB) and checks its SHA-256.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
name="cohere-asr-v2-nano-coreml"
dest="$root/Model/$name"
sha="035235ff44cb9bf84428615c3f1a836b62dd7458eff810bb499cce273963b8e3"
url="https://github.com/EliseiNicolae/RogerThat/releases/download/models-v1/$name.tar"
mac_copy="$HOME/Library/Application Support/FluidAudio/Models/$name"
stamp=".fluidvoice-archive-sha256"

if [ -f "$dest/$stamp" ] && [ "$(cat "$dest/$stamp")" = "$sha" ]; then
    exit 0
fi

mkdir -p "$root/Model"
work="$(mktemp -d "$root/Model/.fetch.XXXXXX")"
trap 'rm -rf "$work"' EXIT

if [ -f "$mac_copy/$stamp" ] && [ "$(cat "$mac_copy/$stamp")" = "$sha" ]; then
    echo "Copying the voice model the Mac app installed"
    cp -cR "$mac_copy" "$work/$name" 2>/dev/null || cp -R "$mac_copy" "$work/$name"
else
    echo "Downloading the voice model (about 403 MB)"
    curl --fail --location --silent --show-error --output "$work/model.tar" "$url"
    actual="$(shasum -a 256 "$work/model.tar" | cut -d' ' -f1)"
    if [ "$actual" != "$sha" ]; then
        echo "error: the downloaded voice model has the wrong checksum ($actual)" >&2
        exit 1
    fi
    mkdir "$work/unpacked"
    tar -xf "$work/model.tar" -C "$work/unpacked"
    manifest="$(find "$work/unpacked" -name cohere_v2.json -maxdepth 3 | head -1)"
    if [ -z "$manifest" ]; then
        echo "error: the downloaded voice model has no cohere_v2.json" >&2
        exit 1
    fi
    mv "$(dirname "$manifest")" "$work/$name"
    printf '%s' "$sha" > "$work/$name/$stamp"
fi

rm -rf "$dest"
mv "$work/$name" "$dest"
echo "Voice model ready in $dest"
