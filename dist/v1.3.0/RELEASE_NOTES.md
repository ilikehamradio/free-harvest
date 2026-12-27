# Free Harvest v1.3.0

The first release from this fork. It has everything in SloPOS v1.2.2, plus:

- **More dryers connect by themselves.** Dryers on firmware build 644170 or later,
  such as `6.3.667160`, now get the right handshake automatically. Before, a
  `6.3.667160` dryer stayed on "Dryer not connected" until a setting was changed
  by hand.
- **A simple installer.** Plug in the board and run `bash install.sh` (Linux;
  macOS should work).
- **Every board size.** There are now files for 4, 8 and 16 MB ESP32-S3 boards, and
  the installer picks the right ones.
- **Faster page loads.** The web page is sent compressed, at under a third of the
  size.
- **Opens like an app** from an iPhone home screen or a desktop browser, and has a
  tab icon.
- **MQTT and raw commands** can send quoted text whole and load recipes.

## Updating an adapter you already have

Download the `hr_wifi_adapter` file for **your board's flash size** (an N16R8 board is
16 MB), then upload it in **Settings → Firmware update**. Your settings are kept.

## Not tested yet

- The automatic switch for newer dryers has passed its tests, but the dryer it was
  tried on already had the setting turned on.
- `6.3.667160` has only been seen with the dryer idle, not through a full batch.
- The 4 MB and 8 MB files are built and checked, but haven't been run on a board.
- Loading a recipe over MQTT or a raw command hasn't been tried on a real dryer.
