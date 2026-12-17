================================================================================
SILENT HILL 2 REMAKE - IN-GAME INTERACTIVE MAP MOD (SH2InteractiveMap)
Native 3D Paper Map Collectible Markers for UE4SS v4.0.0
================================================================================

OVERVIEW
--------
SH2InteractiveMap renders crisp, customizable collectible markers directly onto
James's diegetic 3D paper maps in Silent Hill 2 Remake. Because markers are
baked natively into each map sheet's UMG RenderTarget texture, they deform with
the physical paper folds, pan and zoom with zero drift, and react naturally to
James's flashlight beam.

All progress tracking is 100% dynamic and strictly scoped to your currently
loaded save slot (it never reads or modifies global account-wide achievement
files). Fully tested and verified on a complete 100% NG+ playthrough (all
43/43 Steam achievements unlocked).

TRACKED COLLECTIBLE LAYERS
--------------------------
- Memos (Archivist)         : All playthrough memos + NG+ ending notes
- Strange Photos            : All 26/26 Polaroids
- Glimpses of the Past      : All 26/26 nostalgic echoes
- Ending & NG+ Secret Items : Chainsaw, Rebirth, Bliss, Stillness, Dog, & 4 UFO spots
- Standard Key Items        : Optional puzzle/progression keys (off by default)

REQUIREMENTS
------------
- Silent Hill 2 Remake (PC, Steam)
- UE4SS v4.0.0 installed in:
  <GameFolder>\SHProto\Binaries\Win64\ue4ss\

INSTALLATION
------------
1. Install UE4SS v4.0.0 into your game's SHProto\Binaries\Win64\ directory.
2. Copy the SH2InteractiveMap folder into:
   <GameFolder>\SHProto\Binaries\Win64\ue4ss\Mods\SH2InteractiveMap\
3. Make sure enabled.txt is inside the SH2InteractiveMap folder.

IN-GAME HOTKEYS
---------------
- F7 : Instantly toggle all mod markers OFF / ON while viewing any map.
- F8 : Live-reload config.ini without restarting the game and immediately
       refresh open map sheets.

CUSTOMIZATION (config.ini)
--------------------------
Open config.ini in any text editor to adjust layer visibility, collected marker
behavior (hide or show_collected), marker size, RGBA colors, and hotkeys.

UNINSTALLATION
--------------
Delete the SH2InteractiveMap folder from ...\ue4ss\Mods\. This mod never
modifies game files or save files.
