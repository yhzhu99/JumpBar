<p align="center">
  <img src="Resources/AppIcon.png" width="112" height="112" alt="JumpBar app icon" />
</p>

<h1 align="center">JumpBar</h1>

<p align="center">
  <strong>Native Listary-style Quick Switch for macOS Open &amp; Save dialogs — built as a companion to <a href="https://tinycast.dev">Tinycast</a>.</strong>
</p>

<p align="center">
  Pure Swift 6 &middot; Zero third-party dependencies &middot; Zero duplicate disk indexing &middot; Zero clipboard interference
</p>

---

**JumpBar** docks a calm, native floating bar directly beneath every macOS Open and Save dialog so you can jump to any folder in milliseconds using fuzzy search, open Finder windows, pinned Favorites, jump history, or `zoxide`.

JumpBar pairs directly with **[Tinycast](https://tinycast.dev)** and reads its existing local `FileIndex/index.bin` (`TCFIDX01`, read-only, directories only) with lazy reload on file `mtime`/`size` changes — giving you instant full-disk folder search with **zero duplicate background disk crawling**.

## Features

- **Seamless Dialog Docking**: Automatically detects standalone `NSOpenPanel` / `NSSavePanel` windows, attached `AXSheet` modals, and out-of-process sandboxed panels (`openAndSavePanelService` across TextEdit, WeChat, Chrome/Edge, VS Code, and native AppKit apps). Tracks dialog width cleanly (`460–920 pt`), flips above the dialog near screen bottom edges, and handles multi-display setups without stealing focus.
- **Zero-Clipboard, IME-Safe Path Switching**: Navigates dialogs via native `⇧⌘G` and direct Accessibility value injection (`AXUIElementSetAttributeValue`), never touching `NSPasteboard` and never typing raw characters through input methods (Rime, Pinyin, Japanese, Korean). Handles spaces, Unicode/CJK names, and symlinks cleanly.
- **Tinycast Companion Index (Zero Duplicate Indexing)**: Reads `~/Library/Application Support/com.abueammar.tinycast/FileIndex/index.bin` read-only with strict bounds checking, extracting directories only and reloading lazily when the file changes on disk.
- **Effortless Zero-Shortcut Listary Flow**:
  - **Search Directly**: Click `Search folders…` under any Open/Save dialog to immediately see your open Finder windows, Favorites, and Recent & Frequent folders — or start typing to fuzzy-search Tinycast's entire folder index.
  - **1-Click Bar Controls**: Jump straight to active Finder windows via inline chips, or open **Recent History** (`clock`), **Favorites** (`star`), and **Quick Actions** (Pin Current Folder, Copy Path, Reveal in Finder, Ignore App) with a single click — zero shortcuts to memorize.
  - **Click Background Finder Window**: Click a visible Finder window behind an active Open/Save dialog to jump the dialog straight to that folder.
  - **Optional Power-User Hotkeys**: `⌃G` (Smart Switch: Finder first, press again to search) and `⌃⇧G` (focus search) are quietly supported and customizable in Preferences.
- **Unified Folder Sources**:
  1. **Open Finder Windows** (frontmost first, queried asynchronously with bounded timeout)
  2. **Pinned Favorites** (persisted with macOS bookmarks so renamed/moved folders stay linked)
  3. **Per-App & Global Jump History** (frecency-weighted, boosting each app's recent targets)
  4. **Optional `zoxide` Integration** (auto-detected, off-main-thread `zoxide query -ls` with caching)
  5. **Tinycast Folder Index** (sole full-disk folder search backend; sub-5 ms in-memory fuzzy search)
  6. **Direct Path Entry** (`~/…` or `/…` with real-time existence status and immediate single-level subdirectory completion)
- **Native macOS Craft**: Pure Swift 6 + Apple system frameworks (`AppKit`, `SwiftUI`, `ApplicationServices`, `Carbon`, `ServiceManagement`). Adaptive Light & Dark `NSVisualEffectView`, monochrome menu bar template icon, Launch at Login, and per-app exclusion list.

## Keyboard Shortcuts

Shortcuts are registered dynamically **only while an Open or Save dialog is open**, so `⌃G` never interferes with Terminal, editors, or browsers.

| Shortcut | Action |
| :--- | :--- |
| `⌃G` | Smart Switch: jump to frontmost Finder window; press again to focus search |
| `⌃⇧G` | Focus JumpBar fuzzy search directly |
| `↑` / `↓` or `⌃P` / `⌃N` | Move selection |
| `Enter` | Jump dialog to selected folder and return focus to the dialog |
| `⌘1` – `⌘9` | Instant jump to top 9 results |
| `⌘D` | Pin or unpin selected folder as a Favorite |
| `Tab` | Autocomplete selected folder path into search input |
| `Esc` | Clear query, collapse dropdown, or return focus (never closes the file dialog) |

## Requirements

- macOS 14.0+ (Apple Silicon or Intel)
- Swift 6.0+ toolchain (Xcode or macOS Command Line Tools)
- **[Tinycast](https://tinycast.dev)** recommended for instant full-disk folder search (JumpBar still works with Finder windows, Favorites, History, `zoxide`, and direct `~/` or `/` paths even when Tinycast is not installed)

## Quickstart

### Build & Install Locally

```bash
git clone https://github.com/yhzhu99/JumpBar.git
cd JumpBar

# Optional: create a local code signing identity so macOS Accessibility permission persists across rebuilds
./scripts/setup-codesign.sh

# Build release bundle (dist/JumpBar.app) and install to /Applications/JumpBar.app
./scripts/install-local.sh
open /Applications/JumpBar.app
```

On first launch, JumpBar opens a clean setup window to grant **Accessibility** (required to dock beneath dialogs and switch paths) and **Finder Automation** (recommended for open Finder window detection).

### Development & Tests

```bash
# Build debug executable
swift build

# Run JumpBarCore test suite (with Xcode)
swift test

# Run JumpBarCore test suite (Command Line Tools only, without Xcode)
swift test --disable-xctest --enable-swift-testing \
  -Xswiftc -load-plugin-library \
  -Xswiftc /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib

# Build signed app bundle without installing
./scripts/build-mac.sh
```

## Architecture

```text
Sources/
├── JumpBarCore/                 # Pure Swift 6 logic (Sendable, unit-tested)
│   ├── Models.swift             # Domain models, config schema, Tinycast status
│   ├── TinycastIndexReader.swift# Bounds-checked TCFIDX01 v2 binary reader & lazy mtime/size store
│   ├── FuzzyMatcher.swift       # Multi-token DP subsequence scorer with boundary & basename bonuses
│   ├── DirectoryRanker.swift    # Categorized empty-state & unified fuzzy + frecency ranker
│   ├── ZoxideLoader.swift       # Optional cached async zoxide query loader
│   ├── ConfigStore.swift        # JSON persistence + macOS bookmark resolution + history
│   ├── DockGeometry.swift       # AX-to-Cocoa conversion & multi-display clamping/flipping
│   ├── DialogHeuristics.swift   # Pure Open/Save & GoToWindow AX classification rules
│   └── PathUtilities.swift      # Normalization, tilde abbreviation, canonicalization
└── JumpBarApp/                  # Native AppKit & SwiftUI shell
    ├── AccessibilityMonitor.swift   # AXObserver + NSWorkspace + XPC panel tracking
    ├── PathInjector.swift           # Zero-clipboard, IME-safe ⇧⌘G -> AX path injection engine
    ├── FinderBridge.swift           # Off-main-thread Finder window reader & background click detector
    ├── HotkeyManager.swift          # Dynamic Carbon global hotkeys (active only during dialogs)
    ├── CompanionPanelController.swift # Non-activating floating NSPanel coordinator
    ├── CompactBarView.swift         # Locked 42pt NSVisualEffectView companion bar
    ├── ResultsPopoverView.swift     # Expandable fuzzy results list with highlights & inline pin
    ├── StatusBarController.swift    # Monochrome menu bar status item
    ├── OnboardingWindowController.swift # Permissions & Tinycast companion status setup
    └── PreferencesWindowController.swift # Tabbed General / Sources / Shortcuts / Ignored Apps UI
```

Configuration is stored as human-readable JSON at:

```text
~/Library/Application Support/JumpBar/config.json
```

## License

MIT — see [LICENSE](LICENSE).
