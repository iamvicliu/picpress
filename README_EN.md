# PicPress

[简体中文](./README.md)

One-click local offline image compression right from the macOS Finder context menu: zero uploads, zero runtime dependencies, zero background memory usage, and an all-in-one bundle of roughly 6 MB.

## Why PicPress

Online image compressors require uploading your files and often cap batch sizes, while many desktop apps weigh over 100 MB or require manual CLI setup. PicPress ships as a native macOS Finder Quick Action: it uses no background memory when idle, triggers from a single right-click, shows a lightweight native frosted-glass progress HUD in the top-right corner, and writes the optimized file right next to the original in a fraction of a second.

## Highlights

- **100% Local & Offline**: Every image is processed locally on your Mac with no network access, no uploads, and no file limits.
- **Self-Contained**: Bundles top-tier open-source compression engines and dynamic libraries inside the workflow—no Homebrew, Python, or Node.js required.
- **Non-Destructive**: Never overwrites originals. Compressed copies are saved alongside the source with a `_tiny` suffix (auto-numbered on name collisions).
- **Smart Size Guard**: Automatically compares before/after sizes. If an image is already optimal, PicPress skips writing a larger copy and lets you know.
- **Native macOS Experience**: Written in pure Swift/AppKit with a non-activating floating HUD, hover-to-pause auto-dismiss, and a one-click Reveal in Finder button.
- **Concurrent Batch Processing**: Compresses multiple selected images concurrently (up to 4 workers) and supports cancelling remaining tasks at any time.

## Supported Formats & Strategy

| Input Format | Pipeline | Output Format | Typical Result |
|---|---|---|---|
| **PNG** | Perceptual quantization + lossless deep optimization | `*_tiny.png` | Typically 50%–80% smaller while preserving color profiles and alpha transparency |
| **JPG / JPEG** | Lossless EXIF orientation normalization + progressive high-efficiency encoding (with lossless fallback) | `*_tiny.jpg` | Visually transparent savings without rotation issues |
| **HEIC / HEIF** | Orientation-corrected conversion to compressed universal JPG | `*_tiny.jpg` | Improves cross-platform compatibility while shrinking file size |
| **WebP** | Automatic transparency detection: transparent images convert to compressed PNG; opaque images convert to compressed JPG | `*_tiny.png` / `*_tiny.jpg` | Converts to universally supported formats at small file sizes |
| **GIF** | Gentle lossy optimization first, automatically falling back to pure lossless optimization if needed | `*_tiny.gif` | Preserves animation while typically reducing size by 30%–65% |

> Note: Animated WebP and multi-frame HEIC files are currently skipped without modifying the original file.

## Requirements

- **Tested**: Apple Silicon (M1 / M2 / M3 / M4) Macs running macOS 15 (Sequoia) or later.

> [!WARNING]
> **⚠️ Untested**: Intel Macs and macOS 14 (Sonoma) or earlier have not been tested on physical hardware. If you are on those platforms, please build from source using the instructions below.

## Installation

1. Download the latest `PicPress-macOS-arm64.zip` from the **Releases** page.
2. **Unzip the archive completely** (do not run scripts from inside an archive preview).
3. Open the extracted folder and double-click the installer script (`*.command` for install) to copy the Quick Action into `~/Library/Services/`, clear the quarantine flag, and refresh the Finder services cache.

### Bypassing macOS Gatekeeper on First Launch

Because this is an independent open-source project without a paid Apple Developer notarization certificate, macOS may warn that the developer cannot be verified. You can allow it in either of two ways:

- **Via System Settings (Recommended)**: Right-click the installer script and choose **Open**. If still blocked, open **System Settings → Privacy & Security**, scroll to the bottom, and click **Open Anyway**.
- **Via Terminal**: Remove the quarantine attribute from the extracted folder before running the installer:
  ```bash
  xattr -dr com.apple.quarantine ~/Downloads/PicPress-macOS
  ```
  (Replace the path with your actual extracted folder location.)

## Usage

1. Select one or more images in **Finder**.
2. Right-click → **Quick Actions** → select the PicPress Quick Action.
3. Watch the floating HUD in the top-right corner, then click **Reveal in Finder** when done.
   - If the action does not appear under **Quick Actions**, click **Quick Actions → Customize…** and enable it in the list.

## Uninstall

Double-click the included uninstall script, or simply remove the workflow bundle from `~/Library/Services/`.

---

## Architecture & Building from Source

### Project Layout

```text
picpress/
├── src/
│   ├── LocalImageCompressor.swift   # Core engine dispatcher, CLI runner, and native HUD
│   └── generate_icon.swift          # Programmatic AppIcon generator
├── workflow/                        # Automator Quick Action template
├── installer/                       # Install/uninstall scripts and offline guide
└── scripts/
    ├── build.sh                     # End-to-end build & packaging script
    └── bundle_engines.py            # Fetches upstream bottles and relocates dylibs
```

### Bundled Engines

- **PNG**: `pngquant` + `oxipng`
- **JPEG**: `mozjpeg` (`cjpeg` / `jpegtran`)
- **GIF**: `gifsicle`
- **WebP / HEIC Decoding & Color Management**: macOS native `ImageIO` / `CoreGraphics`

### Build Locally

Requires Xcode Command Line Tools (`xcode-select --install`). Homebrew installation is not required.

```bash
git clone https://github.com/iamvicliu/picpress.git
cd picpress
./scripts/build.sh
```

The build script compiles the Swift binary, generates the icon, downloads and verifies official upstream engine bottles for your architecture, rewrites all dynamic library references to `@loader_path`, runs static and minimal-environment checks, and outputs a ready-to-share archive under `dist/`.

To target a specific bottle tag explicitly:

```bash
./scripts/build.sh --tag arm64_sequoia
```

### Headless CLI Mode

You can also invoke the compiled binary directly without the floating HUD for shell scripts or automation:

```bash
"$HOME/Library/Services/<workflow-name>.workflow/Contents/Resources/LocalImageCompressor" --no-hud /path/to/photo.png
```

Execution logs are written to `~/Library/Logs/picpress.log` with automatic size capping (~200 KB).

## License & Third-Party Notices

PicPress is licensed under the [GNU GPL v3.0](./LICENSE). See [THIRD_PARTY_LICENSES.md](./THIRD_PARTY_LICENSES.md) for the full list of bundled open-source compression engines and libraries.
