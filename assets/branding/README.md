# Frek Remote branding assets

The Frek Remote mark is the frek.org tomato in green, on a slate squircle.

## Geometry

The fruit silhouette, the stalk and the four leaves are **traced from the supplied reference
artwork**, not redrawn: the reference's colour regions were segmented, their contours simplified and
converted to cubic béziers, so the stalk's S-curve and taper, the two broad leaves and the two
drooping ones keep the reference's exact shapes and angles. The stalk sits behind the leaves and the
leaves cross in front of it at the crown, matching the original stacking. Colours are the Frek Remote
greens below, in place of the reference's purple.

## Palette

| Part | Colors |
|---|---|
| Icon tile | `#323b46` → `#252c36` (linear), squircle radius 215/1024 |
| Fruit | `#c6f6d5` 0% → `#86efac` 18% → `#34d058` 42% → `#1fa84f` 68% → `#12813f` 88% → `#0a5c30` 100% (radial, highlight at 30%/24%) |
| Leaves | `#3cc06c` → `#2ea95c` → `#1a8c46` |
| Stem | `#16a34a` (flat) |
| Gloss | soft radial `#f4fff8` at 24% through `#f0fff6` at 8% to transparent (no hard edge) |
| Shadow | drop shadow `dy 14`, blur `16` at 26%, plus a soft contact ellipse under the fruit |

## Files

| Path | Size | Use |
|---|---|---|
| `frek-mark.svg` | 1024×1024, transparent | the mark alone — README, docs, in-app top bar |
| `frek-icon.svg` | 1024×1024 | full app icon: slate squircle + glossy fruit + soft shadow |
| `frek-icon-small.svg` | 1024×1024 | **derived** from `frek-icon.svg`: same paths, art scaled 1.06 and nudged down, drop shadow and contact shadow dropped, so 16–32 px renders keep the silhouette |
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

`frek-icon-small.svg` is regenerated from the master icon, not hand-drawn: remove the
`filter="url(#soft)"` group wrapper and the `cx="512" cy="928"` contact ellipse, then wrap the art
in `translate(0 12) translate(512 497) scale(1.06) translate(-512 -497)`.

`apps/desktop/build/` carries the same `icon.png`, `icon.icns` and `icon.ico` for electron-builder,
and `apps/desktop/src/renderer/assets/frek-mark.svg` is the copy the Vite build imports for the
in-app top bar (Vite can only inline assets inside the app root).

The Electron main process also calls `app.dock.setIcon()` with `build/icon.png` when it runs from the
source tree, because a development run launches the Electron binary and would otherwise show the
stock Electron icon in the Dock.

macOS caches app icons per bundle path: after replacing `build/icon.icns` and rebuilding, a stale
icon can stick around until you run `killall Dock` (or `touch` the `.app`).
