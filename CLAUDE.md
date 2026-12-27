# Anothershot

Native macOS screenshot tool written in Blood. It hides API keys, tokens and emails before you share a capture.

## Rules
- Domain logic lives in Blood. `native/` is a thin Objective-C adapter; `native/anothershot_mac.h` is the contract.
- Everything stays on device. No network access, ever.
- Secrets are covered with fake frosted glass: it looks translucent but is computed only from pixels around the secret. Never blur or blend the real pixels: that can be reversed.
- Detection is an aid, not a guarantee. The review window opens every time. The capture is on the clipboard while it is open, always with the covers on: the original never leaves the review.
- Code and docs in English. Tests: domain and use cases only.
- Toolchain: Blood 0.0.23, pre-alpha. Run `blood guide` for the language.
