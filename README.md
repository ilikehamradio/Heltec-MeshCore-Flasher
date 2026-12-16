# Heltec MeshCore Flasher

Builds and flashes [MeshCore](https://github.com/ripplebiz/MeshCore) firmware for **Heltec WiFi LoRa 32 V3 and V4** boards (ESP32-S3). It can build:

- a **companion radio** that connects over **WiFi + Bluetooth**, **Bluetooth only** or **WiFi only**
- a **repeater**
- a **repeater + observer** that repeats and uploads what it hears to MQTT brokers
- an **observer only** that uploads to MQTT but doesn't repeat

Observer builds use [agessaman's MQTT observer firmware](https://github.com/agessaman/MeshCore/tree/observer-firmware). By default they upload to TheCommsChannel's TennMesh broker (`tennmesh` preset) and NashMesh (`nashmesh` preset).

Your LoRa region, and your WiFi credentials if you use WiFi, are built into the firmware. The output is a single merged binary ready to flash.

> **Warning:** Don't share the `.bin` file publicly. A companion built with WiFi contains your WiFi credentials, and a repeater or observer build contains your admin password.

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
- `--commit COMMIT` or `-c COMMIT`: build from a specific commit (e.g. `0ec9083`). The commit belongs to upstream MeshCore for companion and repeater builds, or to the observer fork for observer builds. If omitted, the latest commit is used. V4 support and the combined WiFi + Bluetooth build need a recent commit.

The script is interactive. It prompts you for:

1. **Board:** V3, V4, V4 TFT, V4 R8 or V4 R8 TFT
2. **Role:** companion or repeater. Choosing repeater asks for a type: **repeater + observer** *(default)*, **repeater only**, or **observer only** (doesn't repeat).

For a **companion**:

3. **Connection mode:** WiFi + Bluetooth, Bluetooth only, or WiFi only
4. **LoRa region:** the frequency band for your country
5. **WiFi SSID and password:** only when the mode uses WiFi. The password is masked as you type. The Heltec supports 2.4 GHz WiFi only.
6. **Bluetooth PIN:** only when the mode uses Bluetooth. Press Enter for a random PIN shown on the screen, or enter a fixed 6-digit PIN (100000–999999).

For a **repeater or observer**:

3. **Node name** and **admin password**. You use the admin password to log in to the repeater remotely from the MeshCore app.
4. **Location** (optional): latitude and longitude for maps
5. **Radio settings:** TennMesh *(default: 910.525 MHz, BW 62.5, SF 7, CR 8)*, standard USA/Canada (CR 5), or custom
6. **Observers only:** WiFi SSID and password, region code (BNA, TYS, CHA, MEM, TRI or your own), brokers (TennMesh and NashMesh on by default, LetsMesh off by default), and timezone *(default America/Chicago)*

Then:

7. **Confirmation** before the build starts
8. **Flash:** optionally flash directly to a connected device, after a board check. If exactly one connected port looks like a Heltec (a CP2102 for the V3, the ESP32-S3's built-in USB for the V4), it is used automatically. Otherwise you choose from a list where likely Heltecs are marked.
9. **Full chip erase:** optionally wipe the device before flashing

For a repeater or observer, the script applies your settings over USB after flashing: name, admin password, location, radio, repeat on/off, and the observer's WiFi, region code, brokers and timezone. Then it reboots the device. Your settings therefore take effect even if you don't erase the old config. For an observer, the script then waits up to about two minutes and reports whether the node joined WiFi and whether each MQTT broker connected. The same values are also built in as defaults for a freshly erased device. WiFi, repeat on/off and the coding rate are not built in, so set them from the CLI if you flash with another tool.

The observer firmware has no build for the Heltec V4 with TFT display (the V4 R8 TFT is supported). A Heltec V3 without PSRAM can hold at most two TLS (`wss://` or `mqtts://`) broker connections. TennMesh and NashMesh use plain MQTT, so they don't count toward that limit.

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
2. Prompts for board, role and the settings that role needs (see above)
3. Builds a `python:3.12-slim`-based Docker image containing Python, git, PlatformIO and esptool
4. Runs a container that:
   - Clones MeshCore, or the observer fork for observer builds (latest or pinned commit)
   - Sets the default LoRa frequency, bandwidth and spreading factor
   - For companion builds, applies the patches in `patches/` (currently `companion-single-client.patch`: only one Bluetooth or WiFi client at a time, the first one wins, and USB always works). If a patch no longer applies to the chosen MeshCore commit, the build stops
   - If you chose a custom Bluetooth PIN, sets `BLE_PIN_CODE` and patches the companion firmware so that PIN overrides any PIN saved on the device
   - Writes your WiFi credentials (companion) or the repeater/observer defaults to a temporary C header that's force-included into the build, so any characters in the values are escaped correctly
   - Compiles the matching upstream PlatformIO env, e.g. `heltec_v4_companion_radio_ble`
   - Merges the bootloader, partition table, `boot_app0` and firmware into one image with MeshCore's own `mergebin` target
   - Writes the merged binary to your working directory through a bind mount
5. Optionally flashes the device by passing the serial port into a second container with `--device`, and for repeaters and observers applies your settings over the serial CLI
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
