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

**JumpBar** docks a calm, native floating bar directly beneath every macOS Open and Save dialog so you can jump to any file or folder in milliseconds using fuzzy search, open Finder windows, pinned Favorites, jump history, or `zoxide`.

JumpBar pairs directly with **[Tinycast](https://tinycast.dev)** and reads its existing local `FileIndex/index.bin` (`TCFIDX01`, read-only, both files and folders) with lazy reload on file `mtime`/`size` changes — giving you instant full-disk file & folder search with **zero duplicate background disk crawling**.

## Features

- **Seamless Dialog Docking**: Automatically detects standalone `NSOpenPanel` / `NSSavePanel` windows, attached `AXSheet` modals, and out-of-process sandboxed panels (`openAndSavePanelService` across TextEdit, WeChat, Chrome/Edge, VS Code, and native AppKit apps). Tracks dialog width cleanly (`460–920 pt`), flips above the dialog near screen bottom edges, and handles multi-display setups without stealing focus.
- **Full File & Folder Search + Smart Open/Save Semantics**:
  - **Open dialogs**: Clicking or pressing `Enter` on a file navigates directly to its folder and **highlights/selects that exact file**; pressing `⌥Enter` (or clicking the hover folder button) jumps straight to its enclosing folder instead.
  - **Save dialogs**: Selecting a file result navigates straight to its **enclosing folder** without touching the `Save As:` filename field.
  - **Native file-type icons**: Cached `UTType` icons render `.pdf`, `.md`, `.swift`, `.png`, `.docx`, and more with zero per-row disk I/O alongside tinted folder wells.
- **Zero-Clipboard, IME-Safe Path Switching**: Navigates dialogs via native `⇧⌘G` and direct Accessibility value injection (`AXUIElementSetAttributeValue`), never touching `NSPasteboard` and never typing raw characters through input methods (Rime, Pinyin, Japanese, Korean). Handles spaces, Unicode/CJK names, and symlinks cleanly.
- **Tinycast Companion Index (Zero Duplicate Indexing)**: Reads `~/Library/Application Support/com.abueammar.tinycast/FileIndex/index.bin` read-only with strict bounds checking, indexing both folders and files into a compact UTF-8 arena and reloading lazily when the file changes on disk.
- **Effortless Zero-Shortcut Listary Flow**:
  - **Search Directly**: Click `Search files & folders…` under any Open/Save dialog to immediately see your open Finder windows, Favorites, and Recent & Frequent folders — or start typing to fuzzy-search Tinycast's entire file & folder index (including path-fragment queries like `docs/arch` or multi-token queries like `jumpbar readme`).
  - **1-Click Bar Controls**: Jump straight to active Finder windows via inline chips, or open **Recent History** (`clock`), **Favorites** (`star`), and **Quick Actions** (Pin Current Folder, Copy Path, Reveal in Finder, Ignore App) with a single click — zero shortcuts to memorize.
  - **Click Background Finder Window**: Click a visible Finder window behind an active Open/Save dialog to jump the dialog straight to that folder.
  - **Optional Power-User Hotkeys**: `⌃G` (Smart Switch: Finder first, press again to search) and `⌃⇧G` (focus search) are quietly supported and customizable in Preferences.
- **Unified Sources**:
  1. **Open Finder Windows** (frontmost first, queried asynchronously with bounded timeout)
  2. **Pinned Favorites** (persisted with macOS bookmarks so renamed/moved folders stay linked)
  3. **Per-App & Global Jump History** (frecency-weighted, boosting each app's recent targets; file jumps record their enclosing folder cleanly)
  4. **Optional `zoxide` Integration** (auto-detected, off-main-thread `zoxide query -ls` with caching)
  5. **Tinycast File & Folder Index** (sole full-disk search backend; sub-10 ms in-memory fuzzy search across 65,000+ items)
  6. **Direct Path Entry** (`~/…` or `/…` with real-time existence status and immediate single-level file & folder completion)
- **Native macOS Craft**: Pure Swift 6 + Apple system frameworks (`AppKit`, `SwiftUI`, `ApplicationServices`, `Carbon`, `ServiceManagement`). Adaptive Light & Dark `NSVisualEffectView`, monochrome menu bar template icon, Launch at Login, and per-app exclusion list.

## Keyboard Shortcuts

Shortcuts are registered dynamically **only while an Open or Save dialog is open**, so `⌃G` never interferes with Terminal, editors, or browsers.

| Shortcut | Action |
| :--- | :--- |
| `⌃G` | Smart Switch: jump to frontmost Finder window; press again to focus search |
| `⌃⇧G` | Focus JumpBar fuzzy search directly |
| `↑` / `↓` or `⌃P` / `⌃N` | Move selection |
| `Enter` | Open dialogs: select file or enter folder. Save dialogs: jump to folder (or file's enclosing folder) |
| `⌥Enter` | Jump directly to a file's enclosing folder (even inside an Open dialog) |
| `⌘1` – `⌘9` | Instant jump to top 9 results |
| `⌘D` | Pin or unpin selected folder (or file's enclosing folder) as a Favorite |
| `Tab` | Autocomplete selected folder (or file's enclosing folder) path into search input |
| `Esc` | Clear query, collapse dropdown, or return focus (never closes the file dialog) |

## Requirements

- macOS 14.0+ (prebuilt releases for Apple Silicon; Intel Macs can build from source)
- **[Tinycast](https://tinycast.dev)** recommended for instant full-disk file & folder search (JumpBar still works with Finder windows, Favorites, History, `zoxide`, and direct `~/` or `/` paths even when Tinycast is not installed)
- Swift 6.0+ toolchain (Xcode or macOS Command Line Tools) — only required when building from source

## Quickstart

### Download (GitHub Releases)

1. Download the latest `JumpBar-*-macOS-arm64.zip` from [GitHub Releases](https://github.com/yhzhu99/JumpBar/releases/latest).
2. Double-click the `.zip` file to extract **JumpBar.app**, then drag it into your **Applications** folder.
3. **Open JumpBar for the first time:**
   - Double-click **JumpBar** in **Applications**.
   - If macOS shows a security warning, click **Done** (or **OK**), open **System Settings → Privacy & Security**, scroll down to the **Security** section, and click **Open Anyway** next to JumpBar. Confirm with your Mac password or Touch ID, then click **Open**.
   <details>
   <summary>If macOS does not show an "Open Anyway" button</summary>

   Open **Terminal**, run the line below, and open JumpBar again:

   ```bash
   xattr -dr com.apple.quarantine /Applications/JumpBar.app
   ```

   </details>
4. **Grant two permissions in the welcome window:**
   - **Accessibility** *(Required)* — lets JumpBar dock beneath Open and Save dialogs and switch folders for you. Enable **JumpBar** in **System Settings → Privacy & Security → Accessibility**.
   - **Finder** *(Recommended)* — lets JumpBar show your open Finder windows for one-click jumping. Click **Allow** when macOS asks to control Finder (manage anytime in **System Settings → Privacy & Security → Automation → JumpBar → Finder**).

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

On first launch, follow the same **Accessibility** and **Finder** permission steps in JumpBar's welcome window.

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
│   ├── TinycastIndexReader.swift# Bounds-checked TCFIDX01 v2 binary reader (files + folders) & lazy mtime/size store
│   ├── FuzzyMatcher.swift       # Zero-alloc O(QT) ASCII/Unicode DP scorer with boundary & exact-match bonuses
│   ├── DirectoryRanker.swift    # Categorized empty-state & unified 65k+ file/folder fuzzy + frecency ranker
│   ├── ZoxideLoader.swift       # Optional cached async zoxide query loader
│   ├── ConfigStore.swift        # JSON persistence + macOS bookmark resolution + history
│   ├── DockGeometry.swift       # AX-to-Cocoa conversion & multi-display clamping/flipping
│   ├── DialogHeuristics.swift   # Pure Open/Save classification, XPC z-order attribution & jump target resolver
│   └── PathUtilities.swift      # Normalization, tilde abbreviation, canonicalization
└── JumpBarApp/                  # Native AppKit & SwiftUI shell
    ├── AccessibilityMonitor.swift   # AXObserver + NSWorkspace + XPC panel tracking
    ├── PathInjector.swift           # Zero-clipboard, IME-safe ⇧⌘G -> AX path injection engine
    ├── FinderBridge.swift           # Off-main-thread Finder window reader & background click detector
    ├── HotkeyManager.swift          # Dynamic Carbon global hotkeys (active only during dialogs)
    ├── CompanionPanelController.swift # Non-activating floating NSPanel coordinator
    ├── CompactBarView.swift         # Locked 42pt NSVisualEffectView companion bar
    ├── ResultsPopoverView.swift     # Expandable fuzzy results list with native file icons, highlights & actions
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
