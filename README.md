# Kanonotan

A Mac app to choose, tune and serve language models that run on your own computer. *Kanonotan* means "mind" or "thoughts" in Pangasinan, a language of the Philippines.

Kanonotan has no chat: it is made for the coding agents you already use, such as Claude Code, OpenCode and Hermes. The models run on [Splash](https://github.com/incoai/splash), used as it is.

**Status: early development.** What works today:

- **Search Hugging Face** for GGUF and MLX models, with the architectures Splash does not load marked as such.
- **Will it run on this Mac?** Each variant is rated from its size, the context you choose and the memory Metal gives a program, before you download anything.
- **Settings kept for each model**: context, memory, sampling, thinking, Neural Engine and more.
- **Models that need approval**: your Hugging Face token is kept in the macOS keychain, and the app opens the page where you accept the terms.
- **The Splash command** for the model and its settings, ready to copy.

Next: downloads with their progress, starting and stopping the server from the app, and connecting the agents.

The interface is in English and French.

## Requirements

- A Mac with Apple silicon, M3 or later, and macOS 27.
- Splash: `brew install incoai/tap/splash`

## Build

You need Xcode 27 and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

1. In `project.yml`, replace `DEVELOPMENT_TEAM` and `PRODUCT_BUNDLE_IDENTIFIER` with your own.
2. Run `scripts/run.sh`. It runs the tests, builds the app, installs it in `~/Applications` and opens it.

`scripts/release.sh` makes a notarized disk image in `dist/`. It needs a Developer ID certificate.

| Folder | Content |
| --- | --- |
| `App/macOS` | The app, in SwiftUI |
| `Packages/KanonotanKit` | Hugging Face client, memory estimate, settings and keychain, with their tests |

## Privacy

Kanonotan talks to huggingface.co and to nothing else. The token is sent there only, over HTTPS, and never written to a file. There is no tracking.

## Known limits

- The memory rating is an estimate: the weights, the conversation cache and 2 GB for the rest. It counts the whole model as held in memory, so it is stricter than Splash for models that Splash can partly read from the SSD.
- A known architecture is a good sign, not a promise: Splash also checks the sizes of a model's layers.

## Credits

[Splash](https://github.com/incoai/splash) by its authors, under the Apache License 2.0. Kanonotan is an independent project, and does not include it.

## License

[MIT](LICENSE)
