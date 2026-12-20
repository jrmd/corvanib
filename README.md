# Corvanib

Private, on-device dictation for macOS. Hold `fn`, say it, let go: Corvanib transcribes your speech, tidies the ums and punctuation, and pastes the result wherever you're typing.

Speech recognition and clean-up both run on your Mac. There is no account and no cloud; after a one-time model download it works offline.

**[Download Corvanib](https://corvanib.com)** · [Website](https://corvanib.com)

## How it works

1. **Speech to text.** [Parakeet](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) and [Cohere Transcribe 2.0](https://huggingface.co/CohereLabs/cohere-transcribe-2.0) (2.0 and Nano, with verbatim or clean transcript modes) models run through [FluidAudio](https://github.com/FluidInference/FluidAudio) on the Apple Neural Engine.
2. **Clean-up.** Either a tiny Core ML sequence tagger ([Corvanib Clean Tagger](https://huggingface.co/bonusobjective/corvanib-clean-tagger) in 68M or 32M, running on CPU in a few milliseconds with zero hallucination) or a language model ([Corvanib Clean 1.7B](https://huggingface.co/bonusobjective/corvanib-clean-1.7b) in Q8 or Q4, or any GGUF you pick from Hugging Face) running through [llama.cpp](https://github.com/ggml-org/llama.cpp). It removes filler words, fixes repeats and self-corrections, and restores punctuation without rewriting what you meant.
3. **Insert.** The text is pasted into the focused app. A personal dictionary corrects names and jargon.

Models are downloaded from Hugging Face on first use and stored locally. Nothing you say is sent anywhere.

### If Corvanib crashes

Corvanib keeps a small local log of recording events, timings, audio formats and memory usage in `~/Library/Logs/Corvanib/corvanib.log`. Open **Settings › About › Diagnostics › Export…** to save the log with recent crash summaries for the installed build. Review the file before sharing it.

## Requirements

- Apple Silicon Mac running macOS 26 or later
- To build: Xcode 26 or later and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)

## Building

```sh
git clone https://github.com/jrmd/corvanib.git
cd corvanib
Packaging/dev.sh
```

`dev.sh` generates the Xcode project, builds the Debug configuration and launches **Corvanib (dev)**. It uses its own bundle identifier (`com.bonusobjective.murmur.dev`), so it has separate permissions, settings and dictionary from the released app and never auto-updates.

`project.yml` is configured with the maintainer's Apple developer team. To build with yours, set it in the environment:

```sh
DEVELOPMENT_TEAM=ABCDE12345 Packaging/dev.sh
```

If you don't have a developer account, build ad-hoc signed instead:

```sh
CORVANIB_ADHOC=1 Packaging/dev.sh
```

Ad-hoc builds work, but macOS ties permissions to the code signature, so you will be asked to re-grant Accessibility and Input Monitoring after each rebuild. Signing with a team avoids that.

Corvanib needs three permissions: Microphone, Accessibility (to paste) and Input Monitoring (to see the dictation key). Onboarding walks through each.

## Tests

`CorvanibCore` is a Swift package, so its tests run without Xcode project generation:

```sh
swift test
```

`TidyLiveTests` run the real clean-up models and are skipped unless you opt in (this downloads the models on first run):

```sh
CORVANIB_LIVE=1 swift test --filter TidyLiveTests
CORVANIB_LIVE=1 CORVANIB_LIVE_MODEL=corvanibClean1_7B swift test --filter TidyLiveTests
```

## Project layout

| Path | What's there |
| --- | --- |
| `Sources/CorvanibCore` | The dictation pipeline: audio capture, speech recognition, clean-up, model storage, dictionary |
| `Sources/Corvanib` | The macOS app: menu bar item, notch overlay, onboarding, settings, text insertion, updates |
| `Tests/CorvanibCoreTests` | Unit tests, plus opt-in live model tests |
| `Packaging` | Dev, build and release scripts, entitlements. See [RELEASING.md](Packaging/RELEASING.md) |
| `project.yml` | XcodeGen spec. `Corvanib.xcodeproj` is generated and not committed |
| `corvanib-icons`, `corvanib-onboarding` | App icon sources and the onboarding design spec |

## Forking and redistributing

The official builds update themselves from `updates.corvanib.com` using a Sparkle signing key that is not in this repository. If you distribute your own build, change the following in `project/Info.plist` and `project.yml` so your users aren't pointed at the official feed:

- `SUFeedURL` and `SUPublicEDKey` (generate a key pair with Sparkle's `generate_keys`)
- `PRODUCT_BUNDLE_IDENTIFIER`
- `DEVELOPMENT_TEAM`

Please also give your build a different name and icon so it isn't mistaken for the official app.

## Contributing

Issues and pull requests are welcome. For anything beyond a small fix, open an issue first so we can agree on the approach. Run `swift test` before sending a change.

See [CONTRIBUTING.md](CONTRIBUTING.md) for building, tests, code style and the privacy principles a change has to respect.

## License

Corvanib is released under the [MIT License](LICENSE).

It bundles or downloads third-party software and models under their own licenses, listed in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) and in the app under Settings → About → Acknowledgements.
