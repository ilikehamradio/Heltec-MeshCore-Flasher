# Heltec MeshCore Flasher

Builds and flashes [MeshCore](https://github.com/ripplebiz/MeshCore) companion radio firmware for **Heltec WiFi LoRa 32 V3 and V4** boards (ESP32-S3). You choose whether it connects over **WiFi + Bluetooth**, **Bluetooth only** or **WiFi only**.

Your LoRa region, and your WiFi credentials if you use WiFi, are built into the firmware. The output is a single merged binary ready to flash.

> **Warning:** Don't share the `.bin` file publicly if you built it with WiFi. It contains your WiFi credentials.

> This is an unofficial community tool. It isn't affiliated with or endorsed by Heltec Automation or the MeshCore project. "Heltec" and "MeshCore" are used only to describe which hardware and firmware it works with.

---

## Disclaimer

This script is provided **as-is, with no warranty of any kind**. By using it you accept full responsibility for whatever happens to your device, your network, or anything else. Flashing custom firmware carries inherent risk: you can brick your device, void your warranty, or cause other unintended consequences. I am not responsible for any damage, data loss, bricked hardware, or any other outcome resulting from the use of this script. If you don't know what you're doing, proceed with caution or don't proceed at all.

You're responsible for using a frequency and power that are legal where you operate.

---

## Supported Boards

| # | Board | Notes |
|---|-------|-------|
| 1 | Heltec V3 | OLED |
| 2 | Heltec V4 | 2 MB PSRAM, OLED |
| 3 | Heltec V4 with TFT display | 2 MB PSRAM, TFT |
| 4 | Heltec V4 R8 | 8 MB PSRAM, OLED |
| 5 | Heltec V4 R8 with TFT display | 8 MB PSRAM, TFT |

The V4 and V4 R8 use different pins, so the right build matters. If you choose to flash, the script reads the chip's PSRAM size first and warns you if it doesn't match the board you picked.

---

## Connection Modes

| Mode | What you get |
|------|--------------|
| **WiFi + Bluetooth** *(default)* | The radio advertises over Bluetooth **and** joins your WiFi network, so you can connect with whichever suits you. |
| **Bluetooth only** | Bluetooth only. WiFi support is still compiled in but stays off. You can turn it on later from the app's CLI (see below). |
| **WiFi only** | The radio joins your WiFi network and has no Bluetooth. |

In **WiFi + Bluetooth** mode, both links are live, but use **one client at a time**. A client connected over both links at once gets every message twice.

- **Bluetooth:** pair with the PIN shown on the device's screen, or with the fixed PIN you chose at build time. A custom PIN is forced at every boot, so it replaces any PIN already saved on the device, even if you don't erase it.
- **WiFi:** connect your client over TCP to the device's IP address on port **5000**. Your router's client list shows the IP.

### Changing WiFi later (no reflash needed)

On the **WiFi + Bluetooth** and **Bluetooth only** builds, you can change WiFi settings from any client that can send MeshCore CLI commands. Reboot afterwards:

```
set wifi.ssid MyNetwork
set wifi.pwd MyPassword
set wifi.enabled 1      # or 0 to turn WiFi off and run Bluetooth only
set wifi.clear          # forget the saved network and fall back to the built-in one
```

---

## Requirements

- Linux (any distro)
- [Docker](https://docs.docker.com/get-docker/) installed and running
- Internet connection (to pull the base image, clone MeshCore, and download PlatformIO toolchains)

That's it. Everything else (Python, PlatformIO, esptool, build tools) runs inside Docker and is cleaned up automatically when the build finishes.

---

## Usage

```bash
chmod +x buildFirmware.sh
./buildFirmware.sh
```

**Options:**
- `--commit COMMIT` or `-c COMMIT`: build from a specific MeshCore commit (e.g. `0ec9083`). If omitted, the latest commit is used. V4 support and the combined WiFi + Bluetooth build need a recent commit.

The script is interactive. It prompts you for:

1. **Board:** V3, V4, V4 TFT, V4 R8 or V4 R8 TFT
2. **Connection mode:** WiFi + Bluetooth, Bluetooth only, or WiFi only
3. **LoRa region:** the frequency band for your country
4. **WiFi SSID and password:** only when the mode uses WiFi. The password is masked as you type.
5. **Bluetooth PIN:** only when the mode uses Bluetooth. Press Enter for a random PIN shown on the screen, or enter a fixed 6-digit PIN (100000–999999).
6. **Confirmation** before the build starts
7. **Flash:** optionally flash directly to a connected device, after a board check
8. **Full chip erase:** optionally wipe the device before flashing

The finished file is written to the directory you ran the script from. Its name follows the pattern `meshcore-<board>-<mode>-merged.bin`, for example `meshcore-heltec_v4-wifi-ble-merged.bin`.

---

## LoRa Regions

| # | Region | Frequency |
|---|--------|-----------|
| 1 | USA / Canada *(default)* | 910.525 MHz |
| 2 | USA / Canada (alternate 1) | 907.875 MHz |
| 3 | USA / Canada (alternate 2) | 927.875 MHz |
| 4 | Europe / UK | 869.525 MHz |
| 5 | Europe (alternate) | 868.731 MHz |
| 6 | Australia / New Zealand | 915.8 MHz |
| 7 | New Zealand (alternate) | 917.375 MHz |

> If you're unsure which to pick, go with option 1 for North America or option 4 for Europe, and check with your local MeshCore network to confirm.

---

## What the Script Does

1. Checks that Docker is installed and the daemon is running
2. Prompts for board, connection mode, region, WiFi credentials, Bluetooth PIN and confirmation
3. Builds a `python:3.12-slim`-based Docker image containing Python, git, PlatformIO and esptool
4. Runs a container that:
   - Clones MeshCore (latest or pinned commit)
   - Sets the default LoRa frequency, bandwidth and spreading factor
   - If you chose a custom Bluetooth PIN, sets `BLE_PIN_CODE` and patches the companion firmware so that PIN overrides any PIN saved on the device
   - Writes your WiFi credentials to a temporary C header that's force-included into the build, so any characters in the SSID or password are escaped correctly
   - Compiles the matching upstream PlatformIO env, e.g. `heltec_v4_companion_radio_ble`
   - Merges the bootloader, partition table, `boot_app0` and firmware into one image with MeshCore's own `mergebin` target
   - Writes the merged binary to your working directory through a bind mount
5. Optionally flashes the device by passing the serial port into a second container with `--device`
6. Removes the Docker image and all temp files on exit (containers are auto-removed with `--rm`)

---

## Flashing Later

If you skipped flashing during the build, you can flash manually any time with esptool:

```bash
esptool --chip esp32s3 --port /dev/ttyUSB0 --baud 921600 write-flash 0x0 meshcore-heltec_v3-wifi-ble-merged.bin
```

The V3 usually appears as `/dev/ttyUSB0`, and the V4 (native USB) as `/dev/ttyACM0`. If the device doesn't respond, hold **BOOT** and press **RESET** to enter bootloader mode, then retry.

---

## Docker Permissions

If you get a "permission denied" error when the script tries to contact the Docker daemon, either:

```bash
# start the daemon (if it isn't running)
sudo systemctl start docker

# or add yourself to the docker group (requires logout/login)
sudo usermod -aG docker $USER
```

---

## MeshCore Version

By default the script builds from the latest commit on the MeshCore repo. To pin a specific commit (e.g. for reproducibility), use `--commit 0ec9083` or `-c 0ec9083`.
