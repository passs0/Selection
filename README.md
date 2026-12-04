<p align="center">
  <img src="assets/icon_mac.png" width="160" height="160" alt="Selection Icon" />
</p>

<h1 align="center">Selection</h1>

<p align="center">
  A macOS floating text-selection bar and context menu that appears right where you select text.
</p>

<p align="center">
  <a href="https://github.com/passs0/Selection/releases/latest"><img src="https://img.shields.io/github/v/release/passs0/Selection?label=Latest%20Release&color=007AFF" alt="Latest Release" /></a>
  <img src="https://img.shields.io/badge/macOS-15.0%2B%20%7C%20Apple%20Silicon-black?logo=apple" alt="macOS 15.0+" />
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-green" alt="MIT License" /></a>
</p>

<p align="center">
  <img src="assets/selection_demo.gif" width="400" alt="Selection Demo" />
</p>

---

## What it does

- **Quick action pill:** Context-aware pill using native Liquid Glass (`Glass.clear.interactive()`) on macOS 26+ with `NSVisualEffectView` fallback on macOS 15 — `Copy | Look Up | Translate | Find` on read-only text, `Cut | Copy | Paste | Delete` on editable text, and `Paste | Delete | Select` in empty text boxes — plus `Siri` and `>` while hiding on scroll and reappearing when scrolling stops.
- **Native app context menu:** Clicking `>` (or right-clicking the pill) dismisses the pill and opens the active app's real macOS right-click context menu directly on your selection.
- **On-device translation:** Uses Apple's `Translation` framework with configurable target language in Settings.
- **Shortcuts:** Trigger manually anytime with `⌥ Space` or `⌘⇧E`.

## Install

Download **`Selection-1.4.21.dmg`** from [Releases](https://github.com/passs0/Selection/releases/latest) and drag `Selection.app` to `/Applications`.

Grant **System & App Protection Override** (macOS 27.3+) or **Accessibility** (macOS 15–26) in **System Settings → Privacy & Security** so Selection can read selected text across apps.

Or build from source:
```zsh
git clone https://github.com/passs0/Selection.git && cd Selection
./scripts/build_app.sh
open build/Selection.app
```

## Credits

Built with [Google Antigravity](https://antigravity.google) — 100% AI-written code and UI, steered and tested by hand.

## License

[MIT](LICENSE)
