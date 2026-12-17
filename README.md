# SH2InteractiveMap

In-game interactive collectible map mod for **Silent Hill 2 Remake** powered by **UE4SS v4.0.0**.

Markers are injected natively into each map sheet's 3D paper RenderTarget texture, so they deform with the paper folds, pan and zoom with zero drift, and react naturally to James's flashlight. Fully verified on a complete 100% NG+ playthrough (43/43 Steam achievements).

## Features
- **Native 3D Paper Map Rendering:** Works across all resolutions, aspect ratios, and game languages.
- **Strictly Per-Save Progress Tracking:** Reads progress directly from your active save slot in memory (including Glimpses of the Past viewed in earlier unloaded chapters).
- **First Run vs. NG+ Filtering:** Automatically hides NG+-only items on a regular first run and handles NG/NG+ replacement memos.
- **Thematic Ending & NG+ Icons:** Distinct icons and customizable colors for Chainsaw, Rebirth, Dog, Bliss, Stillness, Blue Gem, and all 4 UFO spots.
- **Live Configuration:** Toggle markers with `F7` and live-reload `config.ini` in-game with `F8`.

## Tracked Collectibles
- **Memos** (all *Archivist* memos + NG+ notes)
- **Strange Photos** (all 26/26)
- **Glimpses of the Past** (all 26/26)
- **Ending & NG+ Items** (Chainsaw, Rebirth, Bliss, Stillness, Dog, 4 UFO spots)
- **Standard Key Items** (optional, disabled by default in `config.ini`)

## Requirements
- **Silent Hill 2 Remake** (PC, Steam)
- **UE4SS v4.0.0** installed in `<GameFolder>\SHProto\Binaries\Win64\ue4ss\`

## Installation
1. Install **UE4SS v4.0.0** into `<GameFolder>\SHProto\Binaries\Win64\`.
2. Copy the `SH2InteractiveMap` folder into:
   `<GameFolder>\SHProto\Binaries\Win64\ue4ss\Mods\SH2InteractiveMap\`
3. Verify `enabled.txt` is present inside `SH2InteractiveMap` (no need to edit `mods.txt` if `enabled.txt` discovery is enabled).

## Configuration
Edit `SH2InteractiveMap/config.ini` to customize visible layers, collected display mode (`hide` or `show_collected`), marker size, colors, and hotkeys. Press **F8** in-game to apply changes immediately.

## Uninstallation
Delete the `SH2InteractiveMap` folder from `...\ue4ss\Mods\`. No game files or save files are ever modified.

## License
MIT License ? see `LICENSE` for details.
