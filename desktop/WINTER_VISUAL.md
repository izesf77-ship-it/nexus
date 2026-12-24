# Original winter visual assets

- `src/assets/winter-night.svg` and `src/assets/winter-day.svg` are original vector wallpapers, generated deterministically by `tools/draw-winter-wallpapers.py` from local vector primitives, gradients and a seeded snow field. They do not contain raster imagery, font glyphs, third-party artwork or network URLs.
- `src/assets/winter-garland.svg` is an original small spruce branch ornament with warm golden lights, authored directly as vector geometry.
- `src/winter-theme.css` is scoped to the seasonal theme; explicit global/per-chat wallpaper choices always win. Wallpaper art is static and normal scroll rendering anchors it to the viewport. The tiny title-bar decoration gently brightens only when reduced motion is not requested; it is hidden for small windows. No extra audio or runtime network access.
- `python3 tools/draw-winter-wallpapers.py` reproduces both landscape SVGs without additional dependencies.
