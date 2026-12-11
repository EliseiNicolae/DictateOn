<p align="center">
  <img src="Sources/Fluid/Assets.xcassets/AppIcon.appiconset/icon-256@2x.png" alt="Roger That" width="128" />
</p>

<h1 align="center">Roger That</h1>

<p align="center">
  Voice-to-text dictation for macOS. Press a shortcut, speak, and your words are typed into whatever app you're in.<br />
  Transcription runs on your Mac with Cohere Transcribe 2 Nano, Parakeet v3 or Parakeet v2.
</p>

<p align="center">
  <img src=".github/readme/welcome.gif" alt="The Roger That welcome screen: spoken phrases pass through a waveform and come out as typed text" width="800" />
</p>

<!-- DEMO VIDEO: paste the GitHub video URL on its own line below this comment -->

## How dictation works

1. Click where you want to type, in any app.
2. Press the dictation shortcut and start speaking.
3. Press it again to stop. Roger That pastes what you said where your cursor is.

On a new install the shortcut is Right ⌥, or ⌘ § on keyboards that have a § key. You can change it during setup. To record only while the shortcut is held, change Activation Mode in Settings.

## Setup

The first launch has three screens. The speech model downloads in the background while you go through them, so dictation works when setup ends.

| Welcome | Permissions | Try it |
| :---: | :---: | :---: |
| <img src=".github/readme/onboarding-welcome.png" alt="Welcome screen" /> | <img src=".github/readme/onboarding-permissions.png" alt="Permissions screen with the microphone and Accessibility steps" /> | <img src=".github/readme/onboarding-dictate.png" alt="Dictate anywhere screen with the shortcut, the three steps and a practice box" /> |

Roger That needs two permissions: the microphone, to hear you, and Accessibility, to catch the shortcut and paste into other apps.

## Speech models

Choose the model under Voice Engine. Each one is a one-time download that stays on your Mac.

| Model | Shown in the app as | Languages | Download |
| --- | --- | --- | --- |
| Cohere Transcribe 2 Nano (default) | Cohere Transcribe 2 Nano | 14 languages, picked in Voice Engine | ~403 MB |
| Parakeet TDT v3 | Blazing Fast - Multilingual | 25 languages | ~483 MB |
| Parakeet TDT v2 | Blazing Fast - English | English | ~464 MB |

Cohere Transcribe 2 Nano transcribes Arabic, Dutch, English, French, German, Greek, Italian, Japanese, Korean, Mandarin Chinese, Polish, Portuguese, Spanish and Vietnamese, in the one language picked next to Active (English by default).

Parakeet v3 transcribes Bulgarian, Croatian, Czech, Danish, Dutch, English, Estonian, Finnish, French, German, Greek, Hungarian, Italian, Latvian, Lithuanian, Maltese, Polish, Portuguese, Romanian, Russian, Slovak, Slovenian, Spanish, Swedish and Ukrainian.

All three models need an Apple Silicon Mac. Roger That runs on macOS 15 or later.

---

<p align="center">
  Based on <a href="https://github.com/altic-dev/FluidVoice">FluidVoice</a> by altic-dev, modified since December 2026. Licensed under <a href="LICENSE">GPLv3</a>.
</p>
