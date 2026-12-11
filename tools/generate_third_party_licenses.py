#!/usr/bin/env python3
"""Writes Sources/Fluid/Resources/ThirdPartyLicenses.txt, the license notices shipped inside the app.

Usage: tools/generate_third_party_licenses.py <SourcePackages/checkouts folder>

The checkouts folder is where Xcode resolved the remote packages, for example
~/Library/Developer/Xcode/DerivedData/Fluid-*/SourcePackages/checkouts. Versions come from the
project's Package.resolved. Run it again after adding, removing or updating a package.
"""

import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OUTPUT = ROOT / "Sources/Fluid/Resources/ThirdPartyLicenses.txt"
RESOLVED = ROOT / "Fluid.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"

# Packages kept in this repository: (name, source, version, license, files under Vendor/<folder>)
VENDORED = [
    ("FluidAudio", "https://github.com/altic-dev/FluidAudio", "commit 7f06da9", "Apache License 2.0",
     "FluidAudio", ["LICENSE"]),
    ("fastcluster (part of FluidAudio)", "https://danifold.net/fastcluster.html", "", "BSD 2-Clause",
     "FluidAudio", ["ThirdPartyLicenses/fastcluster-LICENSE.md"]),
    ("VBx (part of FluidAudio)", "https://github.com/BUTSpeechFIT/VBx", "", "Apache License 2.0",
     "FluidAudio", ["ThirdPartyLicenses/vbx-LICENSE.md"]),
    ("DynamicNotchKit", "https://github.com/altic-dev/DynamicNotchKit", "commit 50dc856", "MIT",
     "DynamicNotchKit", ["LICENSE"]),
    ("MediaRemoteAdapter", "https://github.com/ejbills/mediaremote-adapter", "commit 78aae86", "BSD 3-Clause",
     "MediaRemoteAdapter", ["LICENSE"]),
    ("ZeppelinEmbed", "https://github.com/zepdb/zeppelin-embed", "0.4.1", "GNU GPL v3.0",
     "ZeppelinEmbed", []),
]

# Remote packages: (name, Package.resolved identity, license, license and notice files in the checkout)
REMOTE = [
    ("swift-transformers", "swift-transformers", "Apache License 2.0", ["LICENSE"]),
    ("swift-huggingface", "swift-huggingface", "Apache License 2.0", ["LICENSE"]),
    ("swift-jinja", "swift-jinja", "Apache License 2.0", ["LICENSE"]),
    ("swift-collections", "swift-collections", "Apache License 2.0 with Runtime Library Exception", ["LICENSE.txt"]),
    ("swift-crypto", "swift-crypto", "Apache License 2.0", ["LICENSE.txt", "NOTICE.txt"]),
    ("swift-asn1", "swift-asn1", "Apache License 2.0", ["LICENSE.txt", "NOTICE.txt"]),
    ("yyjson", "yyjson", "MIT", ["LICENSE"]),
    ("EventSource", "eventsource", "MIT", ["LICENSE.md"]),
]

MODELS = """Speech models

These are not part of the app. Roger That downloads them when they are first used, from the
"Speech models" release of https://github.com/EliseiNicolae/RogerThat, where each archive carries
its license and notice files.

- Cohere Transcribe 2 Nano, by Cohere and Cohere Labs (https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano),
  converted to Core ML by FluidVoice. Apache License 2.0.
- NVIDIA Parakeet TDT 0.6B v2 and v3 (https://huggingface.co/nvidia), Core ML conversions by FluidInference.
  Creative Commons Attribution 4.0 International.
- NVIDIA Parakeet TDT-CTC 110M (https://huggingface.co/nvidia/parakeet-tdt_ctc-110m), Core ML conversion by
  FluidInference. Creative Commons Attribution 4.0 International.
- Silero VAD, by the Silero Team (https://github.com/snakers4/silero-vad), Core ML conversion by FluidInference.
  MIT License.
"""


def read(path: Path) -> str:
    return path.read_text(encoding="utf-8").strip("\n") + "\n"


def main() -> None:
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    checkouts = Path(sys.argv[1]).expanduser()
    pins = {pin["identity"]: pin for pin in json.loads(RESOLVED.read_text())["pins"]}

    components = []  # (name, source, version, license, [license texts])
    for name, source, version, license_name, folder, files in VENDORED:
        texts = [read(ROOT / "Vendor" / folder / file) for file in files]
        components.append((name, source, version, license_name, texts))
    for name, identity, license_name, files in REMOTE:
        pin = pins[identity]
        version = pin["state"].get("version") or "commit " + pin["state"]["revision"][:7]
        folder = checkouts / pin["location"].rstrip("/").split("/")[-1].removesuffix(".git")
        if not folder.is_dir():
            folder = checkouts / identity
        texts = [read(folder / file) for file in files]
        components.append((name, pin["location"].removesuffix(".git"), version, license_name, texts))

    out = [
        "Roger That open-source licenses",
        "",
        "Roger That is free software under the GNU General Public License v3.0. Its complete source code,",
        "including every component below, is at https://github.com/EliseiNicolae/RogerThat.",
        "Roger That is based on FluidVoice by altic-dev (https://github.com/altic-dev/FluidVoice).",
        "",
        "Roger That is built with these open-source components:",
        "",
    ]
    for name, source, version, license_name, _ in components:
        out.append(f"- {name}{' ' + version if version else ''}: {license_name}. {source}")
    out += ["", "", MODELS]

    # Each distinct license or notice text appears once, followed by the components it belongs to.
    texts: dict[str, list[str]] = {}
    for name, _, _, _, component_texts in components:
        for text in component_texts:
            texts.setdefault(text, []).append(name)
    for text, names in texts.items():
        out += ["", "=" * 78, "Applies to: " + ", ".join(names), "=" * 78, "", text]

    out += ["", "=" * 78, "Applies to: Roger That, ZeppelinEmbed", "=" * 78, "", read(ROOT / "LICENSE")]
    OUTPUT.write_text("\n".join(out), encoding="utf-8")
    print(f"Wrote {OUTPUT.relative_to(ROOT)} ({OUTPUT.stat().st_size:,} bytes, {len(components)} components)")


if __name__ == "__main__":
    main()
