# Frek Remote branding assets

The Frek Remote mark is the frek.org tomato, drawn in green instead of red.

## Palette

| Part | Colors |
|---|---|
| Body | `#86efac` → `#22c55e` → `#15803d` (radial, highlight at 38%/32%) |
| Leaves | `#bbf7d0` → `#16a34a` |
| Stem | `#166534` |
| Icon tile | `#12161c` → `#0b0d10`, green glow `#22c55e` at 22% |

## Files

| Path | Size | Use |
|---|---|---|
| `frek-logo.svg` | 120×120, transparent | the mark alone — README, docs, in-app top bar |
| `frek-icon.svg` | 1024×1024 | full app icon: dark squircle + glow + mark |
| `frek-icon-small.svg` | 1024×1024 | `frek-icon.svg` with the mark drawn larger and the blur dropped, so 16–32 px renders read as a tomato instead of a dot |
| `frek-icon.png` | 1024×1024 | raster app icon |
| `tauri/` | — | Tauri icon set, see below |

`tauri/` is a drop-in `src-tauri/icons` folder: `32x32.png`, `64x64.png`, `128x128.png`,
`128x128@2x.png`, `icon.png`, `icon.icns`, `icon.ico`, the Windows `Square*Logo.png` /
`StoreLogo.png` tiles, and `macos/` with the ten sizes of the macOS `.iconset` the `.icns` was
built from.

Icons ≤32 px are rendered from `frek-icon-small.svg`; everything else from `frek-icon.svg`.

## Regenerating

Rasterize each SVG size directly (resvg, sharp or rsvg-convert all give cleaner edges than
downscaling a 1024 px render), then pack the macOS icon:

```sh
iconutil -c icns icon.iconset -o icon.icns
```

The `.iconset` holds `icon_16x16`, `icon_16x16@2x`, `icon_32x32`, `icon_32x32@2x`, `icon_128x128`,
`icon_128x128@2x`, `icon_256x256`, `icon_256x256@2x`, `icon_512x512` and `icon_512x512@2x`.
`icon.ico` is a PNG-compressed ICO with 16, 24, 32, 48, 64, 128 and 256 px entries.

`apps/desktop/build/` carries the same `icon.png`, `icon.icns` and `icon.ico` for electron-builder,
and `apps/desktop/src/renderer/assets/frek-logo.svg` is the copy the Vite build imports for the
in-app top bar (Vite can only inline assets inside the app root).

The Electron main process also calls `app.dock.setIcon()` with `build/icon.png` when it runs from the
source tree, because a development run launches the Electron binary and would otherwise show the
stock Electron icon in the Dock.

macOS caches app icons per bundle path: after replacing `build/icon.icns` and rebuilding, a stale
icon can stick around until you run `killall Dock` (or `touch` the `.app`).
