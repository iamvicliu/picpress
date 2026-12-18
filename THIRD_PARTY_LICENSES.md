# Third-Party Licenses

PicPress prebuilt macOS release packages bundle the following open-source image compression engines and their runtime dynamic libraries (fetched from official Homebrew bottles and relocated with `@loader_path`).

## Compression Engines

| Component | Purpose | License | Project URL |
|---|---|---|---|
| **pngquant** | Lossy PNG quantization | GPL-3.0-or-later | https://pngquant.org/ |
| **oxipng** | Lossless PNG optimization | MIT | https://github.com/oxipng/oxipng |
| **mozjpeg** (`cjpeg`, `jpegtran`) | High-efficiency JPEG compression & lossless orientation transform | BSD-3-Clause / IJG / Zlib | https://github.com/mozilla/mozjpeg |
| **libwebp** (`cwebp`) | WebP tooling & codec library | BSD-3-Clause | https://chromium.googlesource.com/webm/libwebp |
| **gifsicle** | Lossy & lossless GIF animation optimization | GPL-2.0-only | https://www.lcdf.org/gifsicle/ |

## Runtime Dynamic Libraries

| Library | License | Project URL |
|---|---|---|
| **libpng** | libpng-2.0 | http://www.libpng.org/pub/png/libpng.html |
| **little-cms2** | MIT | https://www.littlecms.com/ |
| **libjpeg-turbo** | IJG / BSD-3-Clause / Zlib | https://libjpeg-turbo.org/ |
| **libtiff** | libtiff | https://libtiff.gitlab.io/libtiff/ |
| **xz** (`liblzma`) | 0BSD / Public Domain | https://tukaani.org/xz/ |
| **zstd** | BSD-3-Clause | https://facebook.github.io/zstd/ |

## Compliance Notice

Because prebuilt release archives include `pngquant` (GPL-3.0-or-later) and `gifsicle` (GPL-2.0-only), PicPress is distributed under the **GNU General Public License v3.0 (GPL-3.0)** (see [LICENSE](./LICENSE)). All bundled binaries are unmodified upstream builds obtained from official Homebrew bottles; their full source code is publicly available from the upstream repositories listed above.
