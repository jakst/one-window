# OneWindow

Lightweight native macOS background utility that ensures switching to an app via **Cmd+Tab** or **clicking its Dock icon** raises **only a single window**—never all windows of the app.

## Features
- **Single-Window `Cmd+Tab`**: Replaces macOS's `Cmd+Tab` HUD with a frosted-glass switcher supporting **Horizontal** (icon bar + separate floating info pill) and **Vertical** layouts, listing either **all open windows** in global MRU order or one icon per app. Releasing `Cmd` raises *only* the selected window.
  - Supports `Tab` / `Shift+Tab`, `↑`/`↓`/`←`/`→`, `Esc` (cancel), `Cmd+W` (close window), `Cmd+Q` (quit app), `Cmd+H` (hide/unhide app), and mouse hover/click.
  - Leaves your same-app window shortcut (e.g., `Cmd+\``) untouched.
- **Single-Window Dock Clicks**: Intercepts plain left-clicks on running Dock app icons and raises *only* that app's most recently used window.
  - Launching closed apps, clicking apps with zero open windows (e.g. Finder opening a new window), right-clicking, modifier-clicking (`Cmd`/`Opt`/`Ctrl`/`Shift`), and drag-and-drop onto Dock icons all pass through natively.
- **Focus-Steal Protection**: Prevents agent-spawned browsers (Playwright/Puppeteer/Chrome for Testing/`--enable-automation`/`--remote-debugging-port`/`--test-type`, inspected via `KERN_PROCARGS2`), unsolicited background launches, and macOS startup window restoration (first 60s) from stealing focus—bouncing focus back to your previously active *single window* (and optionally hiding automated browsers) without interfering with intentional switches (`Cmd+Tab`, Dock clicks, direct window clicks, Raycast/Spotlight, `§`, global hotkeys, or link clicks).
- **Invisible Background Mode**: Runs with no Dock icon and no menu bar icon by default. Reopen `OneWindow` via Spotlight or `/Applications` anytime to open the Settings window (with an option to show the menu bar icon and toggle Launch at Login).

## Build & Install

```bash
./build.sh            # builds ./build/OneWindow.app
./build.sh --install  # builds and installs to /Applications/OneWindow.app
open /Applications/OneWindow.app
```

Grant Accessibility permission in **System Settings → Privacy & Security → Accessibility** when prompted. OneWindow detects permission automatically within ~1.5 seconds (no restart needed).

> **Tip for keeping Accessibility across rebuilds:** `build.sh` automatically signs with a `OneWindow Local Dev` code-signing certificate from your login keychain if present (falling back to ad-hoc signing otherwise). Using a persistent local certificate keeps macOS Accessibility approval intact across rebuilds.
