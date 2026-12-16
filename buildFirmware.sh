#!/usr/bin/env bash
# Heltec MeshCore Flasher
# Builds (and optionally flashes) MeshCore companion radio firmware for
# Heltec WiFi LoRa 32 V3 and V4 boards, with WiFi, Bluetooth, or both.
set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

IMAGE_TAG="meshcore-pio-builder:$$"
DOCKER_CTX="/tmp/meshcore_docker_$$"
ORIGINAL_PWD="$PWD"
MESHCORE_COMMIT=""

usage() {
    echo "Usage: $0 [--commit COMMIT]"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --commit|--c|-c)
            if [[ -z "${2:-}" ]]; then
                echo "Error: --commit requires a value"
                usage
                exit 1
            fi
            MESHCORE_COMMIT="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1"
            usage
            exit 1
            ;;
    esac
done

WIFI_SSID=""
WIFI_PWD=""
BLE_PIN=""

cleanup() {
    echo
    echo -e "${YELLOW}Cleaning up...${NC}"
    if docker image inspect "$IMAGE_TAG" >/dev/null 2>&1; then
        docker rmi "$IMAGE_TAG" >/dev/null 2>&1 \
            && echo -e "${GREEN}  Removed Docker image: ${IMAGE_TAG}${NC}" \
            || echo -e "${RED}  Failed to remove image: ${IMAGE_TAG}${NC}"
    fi
    rm -rf "$DOCKER_CTX"
    unset WIFI_SSID WIFI_PWD 2>/dev/null || true
}
trap cleanup EXIT

check_docker() {
    if ! command -v docker >/dev/null 2>&1; then
        echo -e "${RED}Error: docker is required but not installed.${NC}"
        echo "  Install Docker: https://docs.docker.com/get-docker/"
        exit 1
    fi
    if ! docker info >/dev/null 2>&1; then
        echo -e "${RED}Error: Docker daemon is not running or you lack permission.${NC}"
        echo "  Try:  sudo systemctl start docker"
        echo "  Or:   sudo usermod -aG docker \$USER  (then log out and back in)"
        exit 1
    fi
}

echo -e "${BLUE}==== Heltec MeshCore Flasher (Docker) ====${NC}"
echo

check_docker

# ---------------------------------------------------------------------------
# Board
# ---------------------------------------------------------------------------
# BOARD_PSRAM is the embedded PSRAM size (MB) esptool should report for the
# board's chip; it is used to catch a wrong board choice before flashing.
echo "Select your board:"
echo "  1) Heltec V3                     (ESP32-S3, OLED)"
echo "  2) Heltec V4                     (2 MB PSRAM, OLED)"
echo "  3) Heltec V4 with TFT display    (2 MB PSRAM, TFT)"
echo "  4) Heltec V4 R8                  (8 MB PSRAM, OLED)"
echo "  5) Heltec V4 R8 with TFT display (8 MB PSRAM, TFT)"
echo
echo "  Not sure which V4 you have? The PSRAM size is checked against the"
echo "  connected board before flashing, and you're warned if it doesn't match."
echo
read -rp "Board [1-5, default: 1]: " BOARD_CHOICE
case "${BOARD_CHOICE:-1}" in
    1) ENV_PREFIX="Heltec_v3";        BOARD_NAME="Heltec V3";            BOARD_PSRAM="0" ;;
    2) ENV_PREFIX="heltec_v4";        BOARD_NAME="Heltec V4";            BOARD_PSRAM="2" ;;
    3) ENV_PREFIX="heltec_v4_tft";    BOARD_NAME="Heltec V4 (TFT)";      BOARD_PSRAM="2" ;;
    4) ENV_PREFIX="heltec_v4_r8";     BOARD_NAME="Heltec V4 R8";         BOARD_PSRAM="8" ;;
    5) ENV_PREFIX="heltec_v4_r8_tft"; BOARD_NAME="Heltec V4 R8 (TFT)";   BOARD_PSRAM="8" ;;
    *)
        echo -e "${RED}Invalid selection.${NC}"
        exit 1
        ;;
esac
echo "  Board: $BOARD_NAME"

# ---------------------------------------------------------------------------
# Connection mode
# ---------------------------------------------------------------------------
# Upstream's *_companion_radio_ble envs compile in both the Bluetooth and the
# WiFi (TCP) interface; WiFi only starts when an SSID is set. So:
#   both      -> BLE env + WiFi credentials
#   ble only  -> BLE env, no credentials (WiFi stays off; can be set later)
#   wifi only -> WiFi env + WiFi credentials
echo
echo "Select how your phone/computer will connect to the radio:"
echo "  1) WiFi + Bluetooth  (connect with either, one at a time)"
echo "  2) Bluetooth only"
echo "  3) WiFi only"
echo
read -rp "Connection [1-3, default: 1]: " MODE_CHOICE
case "${MODE_CHOICE:-1}" in
    1) ENV_SUFFIX="companion_radio_ble";  MODE_NAME="WiFi + Bluetooth"; MODE_TAG="wifi-ble"; NEED_WIFI=1 ;;
    2) ENV_SUFFIX="companion_radio_ble";  MODE_NAME="Bluetooth only";   MODE_TAG="ble";      NEED_WIFI=0 ;;
    3) ENV_SUFFIX="companion_radio_wifi"; MODE_NAME="WiFi only";        MODE_TAG="wifi";     NEED_WIFI=1 ;;
    *)
        echo -e "${RED}Invalid selection.${NC}"
        exit 1
        ;;
esac
ENV_NAME="${ENV_PREFIX}_${ENV_SUFFIX}"
echo "  Connection: $MODE_NAME"

# ---------------------------------------------------------------------------
# LoRa region
# ---------------------------------------------------------------------------
echo
echo "Select your LoRa region:"
echo "  1) USA / Canada                (910.525 MHz)"
echo "  2) USA / Canada (alternate 1)  (907.875 MHz)"
echo "  3) USA / Canada (alternate 2)  (927.875 MHz)"
echo "  4) Europe / UK                 (869.525 MHz)"
echo "  5) Europe (alternate)          (868.731 MHz)"
echo "  6) Australia / New Zealand     (915.8 MHz)"
echo "  7) New Zealand (alternate)     (917.375 MHz)"
echo
read -rp "Region [1-7, default: 1]: " REGION_CHOICE
case "${REGION_CHOICE:-1}" in
    1) LORA_FREQ="910.525";     LORA_BW="250"; LORA_SF="11"; REGION_NAME="USA/Canada" ;;
    2) LORA_FREQ="907.875";     LORA_BW="250"; LORA_SF="11"; REGION_NAME="USA/Canada (alt 1)" ;;
    3) LORA_FREQ="927.875";     LORA_BW="250"; LORA_SF="11"; REGION_NAME="USA/Canada (alt 2)" ;;
    4) LORA_FREQ="869.525";     LORA_BW="250"; LORA_SF="11"; REGION_NAME="Europe/UK" ;;
    5) LORA_FREQ="868.731018";  LORA_BW="250"; LORA_SF="11"; REGION_NAME="Europe (alt)" ;;
    6) LORA_FREQ="915.8";       LORA_BW="250"; LORA_SF="11"; REGION_NAME="Australia/NZ" ;;
    7) LORA_FREQ="917.375";     LORA_BW="250"; LORA_SF="11"; REGION_NAME="New Zealand (alt)" ;;
    *)
        echo -e "${RED}Invalid selection.${NC}"
        exit 1
        ;;
esac
echo "  Region: $REGION_NAME ($LORA_FREQ MHz, BW=${LORA_BW} kHz, SF=${LORA_SF})"

# ---------------------------------------------------------------------------
# WiFi credentials
# ---------------------------------------------------------------------------
if [[ "$NEED_WIFI" == "1" ]]; then
    echo
    while [[ -z "$WIFI_SSID" ]]; do
        read -rp "Enter WiFi SSID: " WIFI_SSID
        if [[ ${#WIFI_SSID} -gt 32 ]]; then
            echo -e "${RED}  SSID must be 32 characters or fewer.${NC}"
            WIFI_SSID=""
        fi
    done
    printf "Enter WiFi Password: "
    while IFS= read -r -n 1 -s char; do
        if [[ -z "$char" ]]; then
            break
        elif [[ "$char" == $'\x7f' || "$char" == $'\b' ]]; then
            if [[ -n "$WIFI_PWD" ]]; then
                WIFI_PWD="${WIFI_PWD:0:-1}"
                printf '\b \b'
            fi
        else
            WIFI_PWD+="$char"
            printf '*'
        fi
    done
    echo
    if [[ ${#WIFI_PWD} -gt 63 ]]; then
        echo -e "${RED}Error: WiFi password must be 63 characters or fewer.${NC}"
        exit 1
    fi
fi

# ---------------------------------------------------------------------------
# Bluetooth PIN
# ---------------------------------------------------------------------------
# Upstream's default (BLE_PIN_CODE=123456 on a board with a screen) is a random
# PIN shown on the display. A custom PIN is compiled in and forced at boot, so
# it replaces any PIN already saved on the device even without a chip erase.
if [[ "$ENV_SUFFIX" == "companion_radio_ble" ]]; then
    echo
    echo "Bluetooth PIN: press Enter to use a random PIN shown on the device's screen,"
    echo "or enter a fixed 6-digit PIN (100000-999999)."
    while true; do
        read -rp "Bluetooth PIN [default: random on screen]: " BLE_PIN
        if [[ -z "$BLE_PIN" ]]; then
            break
        elif [[ "$BLE_PIN" =~ ^[1-9][0-9]{5}$ ]]; then
            break
        fi
        echo -e "${RED}  PIN must be 6 digits from 100000 to 999999.${NC}"
    done
fi

OUTPUT_NAME="meshcore-${ENV_PREFIX,,}-${MODE_TAG}-merged.bin"

echo
echo "  Board:      $BOARD_NAME"
echo "  Connection: $MODE_NAME"
[[ "$NEED_WIFI" == "1" ]] && echo "  SSID:       $WIFI_SSID"
if [[ "$ENV_SUFFIX" == "companion_radio_ble" ]]; then
    echo "  BT PIN:     ${BLE_PIN:-random (shown on screen)}"
fi
echo "  Region:     $REGION_NAME"
echo "  Env:        $ENV_NAME"
if [ -n "$MESHCORE_COMMIT" ]; then
    echo "  Commit:     $MESHCORE_COMMIT"
else
    echo "  Commit:     latest"
fi
echo "  Output:     $OUTPUT_NAME"
read -rp "Continue build? (y/N): " CONFIRM
if [[ ! "$CONFIRM" =~ ^[Yy]$ ]]; then
    echo "Aborted."
    exit 0
fi

# ---------------------------------------------------------------------------
# Write Docker build context
# ---------------------------------------------------------------------------
mkdir -p "$DOCKER_CTX"

cat > "$DOCKER_CTX/Dockerfile" <<'DOCKERFILE_EOF'
FROM python:3.12-slim
RUN apt-get update -qq && \
    apt-get install -y --no-install-recommends git curl build-essential && \
    rm -rf /var/lib/apt/lists/*
RUN pip install --quiet platformio esptool
COPY build_inner.sh /build_inner.sh
RUN chmod +x /build_inner.sh
ENTRYPOINT ["/build_inner.sh"]
DOCKERFILE_EOF

# Single-quoted delimiter so nothing inside is expanded by the outer shell;
# the inner script's own $VAR references are resolved at container runtime.
cat > "$DOCKER_CTX/build_inner.sh" <<'INNER_EOF'
#!/usr/bin/env bash
set -euo pipefail

MESHCORE_REPO="https://github.com/ripplebiz/MeshCore.git"
BUILD_DIR="/tmp/meshcore_build"
CREDS_HEADER="/tmp/wifi_creds.h"

if [ -z "${MESHCORE_COMMIT:-}" ]; then
    echo "Fetching latest MeshCore commit..."
    MESHCORE_COMMIT=$(git ls-remote "$MESHCORE_REPO" refs/heads/main | cut -f1)
    echo "  Using latest: $MESHCORE_COMMIT"
else
    echo "  Using commit: $MESHCORE_COMMIT"
fi

echo "Cloning MeshCore..."
git clone "$MESHCORE_REPO" "$BUILD_DIR"
cd "$BUILD_DIR"
git checkout --detach "$MESHCORE_COMMIT"

# Confirm the requested env exists in this MeshCore version.
if ! grep -rqs "^\[env:${ENV_NAME}\]" platformio.ini variants/*/platformio.ini; then
    echo "Error: PlatformIO env '${ENV_NAME}' not found in this MeshCore version."
    echo "       (Heltec V4 support and the combined WiFi + Bluetooth build need a recent commit.)"
    exit 1
fi

echo "Setting LoRa region..."
# The default radio params live in the root platformio.ini ([arduino_base]).
python3 - platformio.ini <<'PYEOF'
import os, sys, re
path = sys.argv[1]
with open(path) as f:
    content = f.read()
for key in ("LORA_FREQ", "LORA_BW", "LORA_SF"):
    content, n = re.subn(rf'-D {key}=[\d.]+', f'-D {key}={os.environ[key]}', content)
    if n == 0:
        sys.exit(f"Error: could not find -D {key} in {path}")
with open(path, "w") as f:
    f.write(content)
PYEOF

if [ -n "${BLE_PIN:-}" ]; then
    echo "Setting Bluetooth PIN..."
    sed -i -E "s/-D BLE_PIN_CODE=[0-9]+/-D BLE_PIN_CODE=${BLE_PIN}/" variants/heltec_v*/platformio.ini
    # Upstream only uses BLE_PIN_CODE when no PIN is saved on the device. Make
    # the compiled-in PIN always win (and overwrite the saved one in memory) so
    # it applies without a chip erase.
    MAIN_CPP="examples/companion_radio/main.cpp"
    PIN_CHECK='if (the_mesh.getNodePrefs()->ble_pin == 0) {'
    if [ "$(grep -cF "$PIN_CHECK" "$MAIN_CPP")" != "1" ]; then
        echo "Error: couldn't find the Bluetooth PIN check in ${MAIN_CPP};"
        echo "       this MeshCore version isn't supported for a custom PIN."
        exit 1
    fi
    sed -i 's|if (the_mesh\.getNodePrefs()->ble_pin == 0) {|the_mesh.getNodePrefs()->ble_pin = BLE_PIN_CODE; /* forced by flasher */ if (false) {|' "$MAIN_CPP"
    grep -qF "/* forced by flasher */" "$MAIN_CPP" || { echo "Error: failed to patch ${MAIN_CPP}"; exit 1; }
fi

if [ "${NEED_WIFI}" = "1" ]; then
    echo "Embedding Wi-Fi credentials..."
    # Credentials go into a C header that is force-included into every
    # translation unit, so any character in the SSID/password is escaped
    # correctly instead of passing through PlatformIO's flag parsing.
    python3 - "$CREDS_HEADER" <<'PYEOF'
import os, sys
def c_str(s):
    out = []
    for b in s.encode("utf-8"):
        c = chr(b)
        if c in '"\\':
            out.append("\\" + c)
        elif 0x20 <= b < 0x7f and c != "?":   # '?' escaped to avoid trigraphs
            out.append(c)
        else:
            out.append("\\%03o" % b)
    return '"' + "".join(out) + '"'
with open(sys.argv[1], "w") as f:
    f.write("#pragma once\n")
    f.write("#undef WIFI_SSID\n#undef WIFI_PWD\n")
    f.write(f"#define WIFI_SSID {c_str(os.environ['WIFI_SSID'])}\n")
    f.write(f"#define WIFI_PWD {c_str(os.environ['WIFI_PWD'])}\n")
PYEOF
    unset WIFI_PWD WIFI_SSID
    # Drop the placeholder -D WIFI_SSID / -D WIFI_PWD flags so they don't clash.
    sed -i -E "/^\s*-D WIFI_(SSID|PWD)=/d" variants/heltec_v*/platformio.ini
    export PLATFORMIO_BUILD_FLAGS="-include ${CREDS_HEADER}"
fi

echo "Building firmware for ${ENV_NAME} (this may take a while on first run)..."
export MERGED_BIN_PATH="/output/${OUTPUT_NAME}"
pio run -e "$ENV_NAME"
pio run -e "$ENV_NAME" -t mergebin

rm -f "$CREDS_HEADER"

if [ ! -f "$MERGED_BIN_PATH" ]; then
    echo "Build finished but ${MERGED_BIN_PATH} was not produced."
    exit 1
fi
chown "${HOST_UID}:${HOST_GID}" "$MERGED_BIN_PATH" 2>/dev/null || true
echo "Merged firmware written to ${MERGED_BIN_PATH}"
INNER_EOF

# ---------------------------------------------------------------------------
# Build image
# ---------------------------------------------------------------------------
echo
echo -e "${YELLOW}Building Docker image...${NC}"
docker build -t "$IMAGE_TAG" "$DOCKER_CTX"

# ---------------------------------------------------------------------------
# Run build container  (--rm auto-removes the container on exit)
# Secrets are passed via exported env vars (-e NAME without a value) so they
# don't appear in the host's process list.
# ---------------------------------------------------------------------------
echo
echo -e "${YELLOW}Building firmware inside container...${NC}"
export WIFI_SSID WIFI_PWD
docker run --rm \
    -e WIFI_SSID \
    -e WIFI_PWD \
    -e NEED_WIFI="$NEED_WIFI" \
    -e BLE_PIN="$BLE_PIN" \
    -e ENV_NAME="$ENV_NAME" \
    -e OUTPUT_NAME="$OUTPUT_NAME" \
    -e LORA_FREQ="$LORA_FREQ" \
    -e LORA_BW="$LORA_BW" \
    -e LORA_SF="$LORA_SF" \
    -e MESHCORE_COMMIT="$MESHCORE_COMMIT" \
    -e HOST_UID="$(id -u)" \
    -e HOST_GID="$(id -g)" \
    -v "${ORIGINAL_PWD}:/output" \
    "$IMAGE_TAG"
unset WIFI_SSID WIFI_PWD

if [ ! -f "${ORIGINAL_PWD}/${OUTPUT_NAME}" ]; then
    echo -e "${RED}Error: ${OUTPUT_NAME} was not produced.${NC}"
    exit 1
fi

echo
echo -e "${GREEN}Build successful!${NC}"
echo "  Merged firmware → ${ORIGINAL_PWD}/${OUTPUT_NAME}"

# ---------------------------------------------------------------------------
# Optional flash (runs esptool inside Docker via --device passthrough)
# ---------------------------------------------------------------------------
echo
read -rp "Flash firmware to device now? (y/N): " FLASH_CONFIRM
if [[ ! "$FLASH_CONFIRM" =~ ^[Yy]$ ]]; then
    echo
    echo -e "${GREEN}Firmware saved to:${NC} ${ORIGINAL_PWD}/${OUTPUT_NAME}"
    echo
    echo -e "${GREEN}Done.${NC}"
    exit 0
fi

echo
echo -e "${YELLOW}Detecting serial ports...${NC}"
PORTS=()
for p in /dev/ttyUSB* /dev/ttyACM* /dev/tty.usbserial* /dev/tty.usbmodem*; do
    [ -e "$p" ] && PORTS+=("$p")
done

if [ ${#PORTS[@]} -eq 0 ]; then
    echo -e "${RED}No serial ports detected. Is the device plugged in?${NC}"
    echo "  Firmware is still available at: ${ORIGINAL_PWD}/${OUTPUT_NAME}"
    exit 1
elif [ ${#PORTS[@]} -eq 1 ]; then
    FLASH_PORT="${PORTS[0]}"
    echo "  Auto-selected port: $FLASH_PORT"
else
    echo "  Available ports:"
    for i in "${!PORTS[@]}"; do
        echo "    $((i+1))) ${PORTS[$i]}"
    done
    read -rp "  Select port number [1-${#PORTS[@]}]: " PORT_NUM
    if ! [[ "$PORT_NUM" =~ ^[0-9]+$ ]] || [ "$PORT_NUM" -lt 1 ] || [ "$PORT_NUM" -gt "${#PORTS[@]}" ]; then
        echo -e "${RED}Invalid selection.${NC}"
        exit 1
    fi
    FLASH_PORT="${PORTS[$((PORT_NUM - 1))]}"
fi

esptool_docker() {
    docker run --rm \
        --entrypoint python3 \
        --device "${FLASH_PORT}:${FLASH_PORT}" \
        -v "${ORIGINAL_PWD}:/output" \
        "$IMAGE_TAG" \
        -m esptool "$@"
}

echo
echo -e "${YELLOW}  If the device doesn't respond, hold BOOT and press RESET, then retry.${NC}"

# Sanity-check the board: compare the chip's embedded PSRAM with the selection.
echo
echo -e "${YELLOW}Checking connected board...${NC}"
CHIP_INFO=$(esptool_docker --chip esp32s3 --port "$FLASH_PORT" flash-id 2>&1 || true)
if grep -q "Embedded PSRAM" <<<"$CHIP_INFO"; then
    DETECTED_PSRAM=$(grep -oE "Embedded PSRAM [0-9]+MB" <<<"$CHIP_INFO" | grep -oE "[0-9]+" | head -1)
elif grep -qiE "Features:" <<<"$CHIP_INFO"; then
    DETECTED_PSRAM="0"
else
    DETECTED_PSRAM=""
fi

if [ -z "$DETECTED_PSRAM" ]; then
    echo -e "${YELLOW}  Couldn't read chip info; skipping the board check.${NC}"
elif [ "$DETECTED_PSRAM" != "$BOARD_PSRAM" ]; then
    case "$DETECTED_PSRAM" in
        0) GUESS="Heltec V3" ;;
        2) GUESS="Heltec V4" ;;
        8) GUESS="Heltec V4 R8" ;;
        *) GUESS="unknown board" ;;
    esac
    echo -e "${RED}  Warning: the connected chip has ${DETECTED_PSRAM} MB PSRAM, which looks like a ${GUESS},${NC}"
    echo -e "${RED}  but you built for ${BOARD_NAME}. Flashing the wrong build may not boot.${NC}"
    read -rp "  Flash anyway? (y/N): " MISMATCH_CONFIRM
    if [[ ! "$MISMATCH_CONFIRM" =~ ^[Yy]$ ]]; then
        echo "Aborted. Re-run and pick the board that matches."
        exit 1
    fi
else
    echo -e "${GREEN}  Board looks right (${DETECTED_PSRAM} MB PSRAM).${NC}"
fi

echo
read -rp "Full chip erase before flashing? Clears all settings/config (y/N): " ERASE_CONFIRM
echo

if [[ "$ERASE_CONFIRM" =~ ^[Yy]$ ]]; then
    echo -e "${YELLOW}Erasing flash on ${FLASH_PORT}...${NC}"
    esptool_docker --chip esp32s3 --port "$FLASH_PORT" --baud 921600 erase-flash
    echo
    echo -e "${GREEN}Erase complete.${NC}"
    echo
fi

echo -e "${YELLOW}Flashing to ${FLASH_PORT}...${NC}"
esptool_docker --chip esp32s3 --port "$FLASH_PORT" --baud 921600 \
    write-flash 0x0 "/output/${OUTPUT_NAME}"

echo
echo -e "${GREEN}Flash complete!${NC}"
if [[ "$ENV_SUFFIX" == "companion_radio_ble" ]]; then
    if [[ -n "$BLE_PIN" ]]; then
        echo "  Bluetooth: pair using PIN ${BLE_PIN}."
    else
        echo "  Bluetooth: pair using the PIN shown on the device's screen."
    fi
fi
if [[ "$NEED_WIFI" == "1" ]]; then
    echo "  WiFi:      once it joins your network, connect over TCP to the device's IP, port 5000."
fi
echo
echo -e "${GREEN}Done.${NC}"
