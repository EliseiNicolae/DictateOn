#!/bin/bash
# Puts Parakeet TDT v2 (English, Core ML) in iOS/Model so the app can carry it. Runs before every build of the app
# and does nothing when the model is already there. It clones the copy the Mac app installed when there is one,
# and otherwise downloads the same archive the Mac app uses (about 464 MB) and checks its SHA-256.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
name="parakeet-tdt-0.6b-v2-coreml"
dest="$root/Model/$name"
sha="307486cda2bec58f29e2c7a049e87dab12713c0721a0a7ae71772818eb976a54"
url="https://github.com/EliseiNicolae/RogerThat/releases/download/models-v1/$name.tar"
mac_copy="$HOME/Library/Application Support/FluidAudio/Models/$name"
stamp=".fluidvoice-archive-sha256"
required=(Preprocessor.mlmodelc Encoder.mlmodelc Decoder.mlmodelc JointDecision.mlmodelc parakeet_vocab.json)

complete() {
    for item in "${required[@]}"; do
        [ -e "$1/$item" ] || return 1
    done
}

if [ -f "$dest/$stamp" ] && [ "$(cat "$dest/$stamp")" = "$sha" ] && complete "$dest"; then
    exit 0
fi

mkdir -p "$root/Model"
work="$(mktemp -d "$root/Model/.fetch.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# The Mac app checks the archive when it installs the model, and keeps no stamp of its own.
if complete "$mac_copy"; then
    echo "Copying the voice model the Mac app installed"
    cp -cR "$mac_copy" "$work/$name" 2>/dev/null || cp -R "$mac_copy" "$work/$name"
else
    echo "Downloading the voice model (about 464 MB)"
    curl --fail --location --silent --show-error --output "$work/model.tar" "$url"
    actual="$(shasum -a 256 "$work/model.tar" | cut -d' ' -f1)"
    if [ "$actual" != "$sha" ]; then
        echo "error: the downloaded voice model has the wrong checksum ($actual)" >&2
        exit 1
    fi
    mkdir "$work/unpacked"
    tar -xf "$work/model.tar" -C "$work/unpacked"
    if ! complete "$work/unpacked/$name"; then
        echo "error: the downloaded voice model is incomplete" >&2
        exit 1
    fi
    mv "$work/unpacked/$name" "$work/$name"
fi
printf '%s' "$sha" > "$work/$name/$stamp"

rm -rf "$dest"
mv "$work/$name" "$dest"
echo "Voice model ready in $dest"
