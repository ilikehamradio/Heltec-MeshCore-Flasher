#!/usr/bin/env bash
# Heltec MeshCore Flasher
# Builds (and optionally flashes) MeshCore firmware for Heltec WiFi LoRa 32 V3
# and V4 boards: a companion radio (WiFi, Bluetooth, or both), a repeater, an
# MQTT observer, or a repeater that is also an observer.
set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

IMAGE_TAG="meshcore-pio-builder:$$"
DOCKER_CTX="/tmp/meshcore_docker_$$"
ORIGINAL_PWD="$PWD"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MESHCORE_COMMIT=""

# Firmware sources. Companion and plain repeater builds use upstream MeshCore;
# observer builds use agessaman's MQTT observer fork, which adds the MQTT
# bridge (and its TennMesh/NashMesh broker presets) to the repeater firmware.
UPSTREAM_REPO="https://github.com/ripplebiz/MeshCore.git"
UPSTREAM_BRANCH="main"
OBSERVER_REPO="https://github.com/agessaman/MeshCore.git"
OBSERVER_BRANCH="observer-firmware"

usage() {
    echo "Usage: $0 [--commit COMMIT]"
    echo "  --commit, -c  Build from a specific commit of the firmware source"
    echo "                (upstream MeshCore, or the observer fork for observer builds)."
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
ADMIN_PWD=""
CONFIG_CMDS=""

cleanup() {
    echo
    echo -e "${YELLOW}Cleaning up...${NC}"
    if docker image inspect "$IMAGE_TAG" >/dev/null 2>&1; then
        docker rmi "$IMAGE_TAG" >/dev/null 2>&1 \
            && echo -e "${GREEN}  Removed Docker image: ${IMAGE_TAG}${NC}" \
            || echo -e "${RED}  Failed to remove image: ${IMAGE_TAG}${NC}"
    fi
    rm -rf "$DOCKER_CTX"
    unset WIFI_SSID WIFI_PWD ADMIN_PWD CONFIG_CMDS 2>/dev/null || true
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

# read_secret PROMPT VAR: read a line without echoing it, printing * per char.
read_secret() {
    local prompt="$1" __var="$2" value="" char
    printf "%s" "$prompt"
    while IFS= read -r -n 1 -s char; do
        if [[ -z "$char" ]]; then
            break
        elif [[ "$char" == $'\x7f' || "$char" == $'\b' ]]; then
            if [[ -n "$value" ]]; then
                value="${value:0:-1}"
                printf '\b \b'
            fi
        else
            value+="$char"
            printf '*'
        fi
    done
    echo
    printf -v "$__var" '%s' "$value"
}

# ask_yn PROMPT DEFAULT(y|n): returns 0 for yes.
ask_yn() {
    local reply
    if [[ "$2" == "y" ]]; then
        read -rp "$1 (Y/n): " reply
        [[ ! "$reply" =~ ^[Nn]$ ]]
    else
        read -rp "$1 (y/N): " reply
        [[ "$reply" =~ ^[Yy]$ ]]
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
# BOARD_USB_IDS are the USB vendor:product IDs the board shows up as, used to
# pick out the Heltec among the connected serial ports.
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
if [[ "$ENV_PREFIX" == "Heltec_v3" ]]; then
    # CP2102 USB-UART bridge (some later V3 revisions use a CH9102).
    BOARD_USB_IDS="10c4:ea60 1a86:55d4"
else
    # The V4 uses the ESP32-S3's built-in USB.
    BOARD_USB_IDS="303a:1001"
fi
echo "  Board: $BOARD_NAME"

# ---------------------------------------------------------------------------
# Role
# ---------------------------------------------------------------------------
echo
echo "What will this radio be?"
echo "  1) Companion  (your phone/computer connects to it to send and receive)"
echo "  2) Repeater   (stands alone and extends the mesh; can also be an observer)"
echo
read -rp "Role [1-2, default: 1]: " ROLE_CHOICE
case "${ROLE_CHOICE:-1}" in
    1) ROLE="companion" ;;
    2)
        echo
        echo "Select the repeater type:"
        echo "  1) Repeater + observer  (repeats, and uploads what it hears to MQTT)"
        echo "  2) Repeater only"
        echo "  3) Observer only        (uploads to MQTT, does not repeat)"
        echo
        read -rp "Repeater type [1-3, default: 1]: " REP_CHOICE
        case "${REP_CHOICE:-1}" in
            1) ROLE="observer_repeater" ;;
            2) ROLE="repeater" ;;
            3) ROLE="observer" ;;
            *)
                echo -e "${RED}Invalid selection.${NC}"
                exit 1
                ;;
        esac
        ;;
    *)
        echo -e "${RED}Invalid selection.${NC}"
        exit 1
        ;;
esac

IS_OBSERVER=0
[[ "$ROLE" == observer* ]] && IS_OBSERVER=1

FW_REPO="$UPSTREAM_REPO"
FW_BRANCH="$UPSTREAM_BRANCH"
NEED_WIFI=0
EMBED_WIFI=0
ENV_SUFFIX=""

case "$ROLE" in
    companion)
        ROLE_NAME="Companion"
        ;;
    repeater)
        ROLE_NAME="Repeater"
        ENV_SUFFIX="repeater"; MODE_TAG="repeater"
        ;;
    observer_repeater)
        ROLE_NAME="Repeater + observer"
        ENV_SUFFIX="repeater_observer_mqtt"; MODE_TAG="observer-repeater"
        ;;
    observer)
        ROLE_NAME="Observer only (no repeating)"
        ENV_SUFFIX="repeater_observer_mqtt"; MODE_TAG="observer"
        ;;
esac
if [[ "$IS_OBSERVER" == "1" ]]; then
    FW_REPO="$OBSERVER_REPO"
    FW_BRANCH="$OBSERVER_BRANCH"
    NEED_WIFI=1
    if [[ "$ENV_PREFIX" == "heltec_v4_tft" ]]; then
        echo -e "${RED}The observer firmware has no build for the Heltec V4 with TFT display.${NC}"
        echo "  Pick \"Repeater only\", or a V4 R8 TFT / OLED board if that's what you have."
        exit 1
    fi
fi
echo "  Role: $ROLE_NAME"

if [[ "$ROLE" == "companion" ]]; then
    # -----------------------------------------------------------------------
    # Connection mode
    # -----------------------------------------------------------------------
    # Upstream's *_companion_radio_ble envs compile in both the Bluetooth and
    # the WiFi (TCP) interface; WiFi only starts when an SSID is set. So:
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
    EMBED_WIFI="$NEED_WIFI"
    echo "  Connection: $MODE_NAME"

    # -----------------------------------------------------------------------
    # LoRa region
    # -----------------------------------------------------------------------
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
    LORA_CR=""
    echo "  Region: $REGION_NAME ($LORA_FREQ MHz, BW=${LORA_BW} kHz, SF=${LORA_SF})"
else
    # -----------------------------------------------------------------------
    # Repeater / observer identity
    # -----------------------------------------------------------------------
    case "$ROLE" in
        repeater) DEFAULT_NODE_NAME="Heltec Repeater" ;;
        *)        DEFAULT_NODE_NAME="Heltec Observer" ;;
    esac
    echo
    while true; do
        read -rp "Node name [default: ${DEFAULT_NODE_NAME}]: " NODE_NAME
        NODE_NAME="${NODE_NAME:-$DEFAULT_NODE_NAME}"
        if [[ $(printf '%s' "$NODE_NAME" | wc -c) -gt 31 ]]; then
            echo -e "${RED}  Name must be 31 bytes or fewer.${NC}"
        else
            break
        fi
    done

    echo
    echo "Admin password: used to log in to the repeater remotely from the MeshCore app."
    while true; do
        read_secret "Admin password (1-15 characters): " ADMIN_PWD
        if [[ -z "$ADMIN_PWD" || $(printf '%s' "$ADMIN_PWD" | wc -c) -gt 15 ]]; then
            echo -e "${RED}  Password must be 1 to 15 characters.${NC}"
            continue
        fi
        read_secret "Confirm admin password: " ADMIN_PWD2
        if [[ "$ADMIN_PWD" != "$ADMIN_PWD2" ]]; then
            echo -e "${RED}  Passwords don't match.${NC}"
            continue
        fi
        unset ADMIN_PWD2
        break
    done

    echo
    echo "Location shown on maps (optional). Press Enter to skip."
    NODE_LAT=""; NODE_LON=""
    while true; do
        read -rp "Latitude  (e.g. 35.9259): " NODE_LAT
        [[ -z "$NODE_LAT" ]] && break
        [[ "$NODE_LAT" =~ ^-?[0-9]{1,2}(\.[0-9]+)?$ ]] && break
        echo -e "${RED}  Enter a decimal latitude, e.g. 35.9259${NC}"
    done
    if [[ -n "$NODE_LAT" ]]; then
        while true; do
            read -rp "Longitude (e.g. -85.4641): " NODE_LON
            [[ "$NODE_LON" =~ ^-?[0-9]{1,3}(\.[0-9]+)?$ ]] && break
            echo -e "${RED}  Enter a decimal longitude, e.g. -85.4641${NC}"
        done
    fi

    # -----------------------------------------------------------------------
    # Radio settings (a repeater must match the network it serves)
    # -----------------------------------------------------------------------
    echo
    echo "Select the radio settings (must match your local mesh):"
    echo "  1) TennMesh (Tennessee)     910.525 MHz, BW 62.5, SF 7, CR 8"
    echo "  2) USA / Canada (standard)  910.525 MHz, BW 62.5, SF 7, CR 5"
    echo "  3) Custom"
    echo
    read -rp "Radio [1-3, default: 1]: " RADIO_CHOICE
    case "${RADIO_CHOICE:-1}" in
        1) LORA_FREQ="910.525"; LORA_BW="62.5"; LORA_SF="7"; LORA_CR="8"; REGION_NAME="TennMesh" ;;
        2) LORA_FREQ="910.525"; LORA_BW="62.5"; LORA_SF="7"; LORA_CR="5"; REGION_NAME="USA/Canada" ;;
        3)
            REGION_NAME="Custom"
            while true; do
                read -rp "  Frequency (MHz, e.g. 910.525): " LORA_FREQ
                [[ "$LORA_FREQ" =~ ^[0-9]{3,4}(\.[0-9]+)?$ ]] && break
                echo -e "${RED}  Enter a frequency in MHz.${NC}"
            done
            while true; do
                read -rp "  Bandwidth (kHz: 7.8 10.4 15.6 20.8 31.25 41.7 62.5 125 250 500): " LORA_BW
                [[ "$LORA_BW" =~ ^(7\.8|10\.4|15\.6|20\.8|31\.25|41\.7|62\.5|125|250|500)$ ]] && break
                echo -e "${RED}  Enter one of the listed bandwidths.${NC}"
            done
            while true; do
                read -rp "  Spreading factor (5-12): " LORA_SF
                [[ "$LORA_SF" =~ ^([5-9]|1[0-2])$ ]] && break
                echo -e "${RED}  Enter a number from 5 to 12.${NC}"
            done
            while true; do
                read -rp "  Coding rate (5-8): " LORA_CR
                [[ "$LORA_CR" =~ ^[5-8]$ ]] && break
                echo -e "${RED}  Enter a number from 5 to 8.${NC}"
            done
            ;;
        *)
            echo -e "${RED}Invalid selection.${NC}"
            exit 1
            ;;
    esac
    echo "  Radio: $REGION_NAME ($LORA_FREQ MHz, BW=${LORA_BW} kHz, SF=${LORA_SF}, CR=${LORA_CR})"
fi

ENV_NAME="${ENV_PREFIX}_${ENV_SUFFIX}"

# ---------------------------------------------------------------------------
# WiFi credentials
# ---------------------------------------------------------------------------
if [[ "$NEED_WIFI" == "1" ]]; then
    echo
    [[ "$IS_OBSERVER" == "1" ]] && echo "The observer uploads over WiFi, so it needs a working network."
    echo -e "${YELLOW}  The Heltec only supports 2.4 GHz WiFi. A 5 GHz-only network won't work;${NC}"
    echo -e "${YELLOW}  on a dual-band router, use the 2.4 GHz name if it has a separate one.${NC}"
    while [[ -z "$WIFI_SSID" ]]; do
        read -rp "Enter WiFi SSID: " WIFI_SSID
        if [[ ${#WIFI_SSID} -gt 32 ]]; then
            echo -e "${RED}  SSID must be 32 characters or fewer.${NC}"
            WIFI_SSID=""
        fi
    done
    read_secret "Enter WiFi Password: " WIFI_PWD
    if [[ ${#WIFI_PWD} -gt 63 ]]; then
        echo -e "${RED}Error: WiFi password must be 63 characters or fewer.${NC}"
        exit 1
    fi
fi

# ---------------------------------------------------------------------------
# Observer (MQTT) settings
# ---------------------------------------------------------------------------
MQTT_PRESETS=()
MQTT_IATA=""
MQTT_TZ=""
if [[ "$IS_OBSERVER" == "1" ]]; then
    echo
    echo "Region code (IATA airport code) the observer reports under:"
    echo "  1) BNA  Nashville / Middle TN"
    echo "  2) TYS  Knoxville / East TN"
    echo "  3) CHA  Chattanooga"
    echo "  4) MEM  Memphis / West TN"
    echo "  5) TRI  Tri-Cities"
    echo "  6) Other"
    echo
    read -rp "Region code [1-6, default: 1]: " IATA_CHOICE
    case "${IATA_CHOICE:-1}" in
        1) MQTT_IATA="BNA" ;;
        2) MQTT_IATA="TYS" ;;
        3) MQTT_IATA="CHA" ;;
        4) MQTT_IATA="MEM" ;;
        5) MQTT_IATA="TRI" ;;
        6)
            while true; do
                read -rp "  3-letter airport code: " MQTT_IATA
                MQTT_IATA="${MQTT_IATA^^}"
                [[ "$MQTT_IATA" =~ ^[A-Z]{3}$ ]] && break
                echo -e "${RED}  Enter 3 letters, e.g. BNA.${NC}"
            done
            ;;
        *)
            echo -e "${RED}Invalid selection.${NC}"
            exit 1
            ;;
    esac

    echo
    echo "MQTT brokers to upload to (each one fills a slot, in this order):"
    while [[ ${#MQTT_PRESETS[@]} -eq 0 ]]; do
        ask_yn "  TennMesh (TheCommsChannel, mqtt.tennmesh.com)?" y && MQTT_PRESETS+=("tennmesh")
        ask_yn "  NashMesh (Nashville, mqtt.nashme.sh)?" y        && MQTT_PRESETS+=("nashmesh")
        ask_yn "  LetsMesh analyzer (US, mqtt-us-v1.letsmesh.net)?" n && MQTT_PRESETS+=("analyzer-us")
        if [[ ${#MQTT_PRESETS[@]} -eq 0 ]]; then
            echo -e "${RED}  Pick at least one broker.${NC}"
        fi
    done

    echo
    read -rp "Timezone [default: America/Chicago]: " MQTT_TZ
    MQTT_TZ="${MQTT_TZ:-America/Chicago}"
    if ! [[ "$MQTT_TZ" =~ ^[A-Za-z_+-]+(/[A-Za-z0-9_+-]+)*$ ]]; then
        echo -e "${RED}Error: timezone should look like America/Chicago.${NC}"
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
MQTT_PRESETS_STR="${MQTT_PRESETS[*]:-}"

echo
echo "  Board:      $BOARD_NAME"
echo "  Role:       $ROLE_NAME"
[[ "$ROLE" == "companion" ]] && echo "  Connection: $MODE_NAME"
if [[ "$ROLE" != "companion" ]]; then
    echo "  Name:       $NODE_NAME"
    [[ -n "$NODE_LAT" ]] && echo "  Location:   $NODE_LAT, $NODE_LON"
    echo "  Radio:      $REGION_NAME ($LORA_FREQ MHz, BW ${LORA_BW}, SF ${LORA_SF}, CR ${LORA_CR})"
else
    echo "  Region:     $REGION_NAME"
fi
[[ "$NEED_WIFI" == "1" ]] && echo "  SSID:       $WIFI_SSID"
if [[ "$IS_OBSERVER" == "1" ]]; then
    echo "  IATA:       $MQTT_IATA"
    echo "  Brokers:    ${MQTT_PRESETS_STR// /, }"
    echo "  Timezone:   $MQTT_TZ"
fi
if [[ "$ENV_SUFFIX" == "companion_radio_ble" ]]; then
    echo "  BT PIN:     ${BLE_PIN:-random (shown on screen)}"
fi
echo "  Source:     ${FW_REPO%.git} (${FW_BRANCH})"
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
mkdir -p "$DOCKER_CTX/patches"

# Firmware patches shipped with the flasher (patches/<role>-*.patch).
if [[ "$ROLE" == "companion" ]]; then
    shopt -s nullglob
    COMPANION_PATCHES=("$SCRIPT_DIR"/patches/companion-*.patch)
    shopt -u nullglob
    if [[ ${#COMPANION_PATCHES[@]} -eq 0 ]]; then
        echo -e "${RED}Error: no companion patches found in ${SCRIPT_DIR}/patches.${NC}"
        echo "  Run the script from a full checkout of the flasher repo."
        exit 1
    fi
    cp "${COMPANION_PATCHES[@]}" "$DOCKER_CTX/patches/"
fi

cat > "$DOCKER_CTX/Dockerfile" <<'DOCKERFILE_EOF'
FROM python:3.12-slim
RUN apt-get update -qq && \
    apt-get install -y --no-install-recommends git curl build-essential && \
    rm -rf /var/lib/apt/lists/*
RUN pip install --quiet platformio esptool
COPY build_inner.sh /build_inner.sh
COPY serial_config.py /serial_config.py
COPY patches /patches
RUN chmod +x /build_inner.sh
ENTRYPOINT ["/build_inner.sh"]
DOCKERFILE_EOF

# Single-quoted delimiter so nothing inside is expanded by the outer shell;
# the inner script's own $VAR references are resolved at container runtime.
cat > "$DOCKER_CTX/build_inner.sh" <<'INNER_EOF'
#!/usr/bin/env bash
set -euo pipefail

BUILD_DIR="/tmp/meshcore_build"
OVERRIDES_HEADER="/tmp/flasher_overrides.h"

if [ -z "${MESHCORE_COMMIT:-}" ]; then
    echo "Fetching latest commit of ${FW_REPO} (${FW_BRANCH})..."
    MESHCORE_COMMIT=$(git ls-remote "$FW_REPO" "refs/heads/${FW_BRANCH}" | cut -f1)
    if [ -z "$MESHCORE_COMMIT" ]; then
        echo "Error: couldn't find branch ${FW_BRANCH} in ${FW_REPO}."
        exit 1
    fi
    echo "  Using latest: $MESHCORE_COMMIT"
else
    echo "  Using commit: $MESHCORE_COMMIT"
fi

echo "Cloning firmware source..."
git clone "$FW_REPO" "$BUILD_DIR"
cd "$BUILD_DIR"
git checkout --detach "$MESHCORE_COMMIT"

# Apply the flasher's firmware patches for this role; a patch that no longer
# applies stops the build rather than silently producing unpatched firmware.
shopt -s nullglob
for patch in /patches/*.patch; do
    echo "Applying $(basename "$patch")..."
    if ! git apply --check "$patch"; then
        echo "Error: $(basename "$patch") doesn't apply to this firmware version (${MESHCORE_COMMIT})."
        echo "       Use --commit with a version it supports, or update the patch."
        exit 1
    fi
    git apply "$patch"
done
shopt -u nullglob

# Confirm the requested env exists in this version.
if ! grep -rqs "^\[env:${ENV_NAME}\]" platformio.ini variants/*/platformio.ini; then
    echo "Error: PlatformIO env '${ENV_NAME}' not found in this firmware version."
    echo "       (Heltec V4 support and the combined WiFi + Bluetooth build need a recent commit.)"
    exit 1
fi

echo "Setting LoRa radio defaults..."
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

# Build-time overrides go into a C header that is force-included into every
# translation unit (after all -D flags), so any character in a string value is
# escaped correctly instead of passing through PlatformIO's flag parsing.
# Repeater/observer values here are only the defaults for a freshly erased
# device; the flasher also applies them over USB after flashing.
python3 - "$OVERRIDES_HEADER" <<'PYEOF'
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
env = os.environ
defs = {}
if env.get("EMBED_WIFI") == "1":
    defs["WIFI_SSID"] = c_str(env["WIFI_SSID"])
    defs["WIFI_PWD"] = c_str(env["WIFI_PWD"])
if env.get("ROLE") != "companion":
    defs["ADVERT_NAME"] = c_str(env["NODE_NAME"])
    defs["ADMIN_PASSWORD"] = c_str(env["ADMIN_PWD"])
    if env.get("NODE_LAT"):
        defs["ADVERT_LAT"] = env["NODE_LAT"]
        defs["ADVERT_LON"] = env["NODE_LON"]
if env.get("IS_OBSERVER") == "1":
    presets = env["MQTT_PRESETS"].split()
    for i in range(6):
        defs[f"MQTT_DEFAULT_SLOT{i+1}_PRESET"] = c_str(presets[i] if i < len(presets) else "none")
    defs["MQTT_DEFAULT_IATA"] = c_str(env["MQTT_IATA"])
    defs["MQTT_DEFAULT_TIMEZONE"] = c_str(env["MQTT_TZ"])
with open(sys.argv[1], "w") as f:
    f.write("#pragma once\n")
    for k, v in defs.items():
        f.write(f"#undef {k}\n#define {k} {v}\n")
PYEOF
unset WIFI_PWD WIFI_SSID ADMIN_PWD
if [ "${EMBED_WIFI}" = "1" ]; then
    # Drop the placeholder -D WIFI_SSID / -D WIFI_PWD flags so they don't clash.
    sed -i -E "/^\s*-D WIFI_(SSID|PWD)=/d" variants/heltec_v*/platformio.ini
fi
export PLATFORMIO_BUILD_FLAGS="-include ${OVERRIDES_HEADER}"

echo "Building firmware for ${ENV_NAME} (this may take a while on first run)..."
export MERGED_BIN_PATH="/output/${OUTPUT_NAME}"
pio run -e "$ENV_NAME"
pio run -e "$ENV_NAME" -t mergebin

rm -f "$OVERRIDES_HEADER"

if [ ! -f "$MERGED_BIN_PATH" ]; then
    echo "Build finished but ${MERGED_BIN_PATH} was not produced."
    exit 1
fi
chown "${HOST_UID}:${HOST_GID}" "$MERGED_BIN_PATH" 2>/dev/null || true
echo "Merged firmware written to ${MERGED_BIN_PATH}"
INNER_EOF

# Applies repeater/observer settings over the USB serial CLI after flashing,
# so they take effect even when the device keeps its existing config.
cat > "$DOCKER_CTX/serial_config.py" <<'SERIAL_EOF'
import os, sys, time
import serial

port = sys.argv[1]
cmds = [c for c in os.environ.get("CONFIG_CMDS", "").split("\n") if c]
SECRET_PREFIXES = ("password ", "set wifi.pwd ")

def masked(cmd):
    for p in SECRET_PREFIXES:
        if cmd.startswith(p):
            return p + "********", cmd[len(p):]
    return cmd, None

def open_port(deadline):
    while time.time() < deadline:
        try:
            s = serial.Serial()
            s.port = port
            s.baudrate = 115200
            s.timeout = 0.2
            s.dtr = False   # keep EN/IO0 released so opening doesn't reset the board
            s.rts = False
            s.open()
            return s
        except (serial.SerialException, OSError):
            time.sleep(1)
    return None

def run(s, cmd, wait):
    s.reset_input_buffer()
    s.write((cmd + "\r").encode())
    end = time.time() + wait
    buf = b""
    while time.time() < end:
        buf += s.read(512)
        i = buf.find(b"  -> ")
        if i >= 0 and b"\n" in buf[i:]:
            break
    for line in buf.decode("utf-8", errors="replace").splitlines():
        if line.startswith("  -> "):
            return line[5:].strip()
    return None

deadline = time.time() + 90
s = open_port(deadline)
if s is None:
    sys.exit(f"Couldn't open {port}.")

print("  Waiting for the device to boot...", flush=True)
ready = False
while time.time() < deadline:
    if run(s, "ver", 2):
        ready = True
        break
if not ready:
    sys.exit("  The device didn't answer on the serial console.")

failed = 0
rebooted = False
for cmd in cmds:
    label, secret = masked(cmd)
    if cmd == "reboot":
        s.write(b"reboot\r")
        print(f"  {label}")
        rebooted = True
        break
    reply = run(s, cmd, 5)
    if reply is None:
        failed += 1
        print(f"  {label}  ->  (no reply)")
        continue
    if secret:
        reply = reply.replace(secret, "********")
    bad = reply.lower().startswith(("err", "unknown")) or "error" in reply.lower()
    if bad:
        failed += 1
    print(f"  {label}  ->  {reply}")
s.close()
if failed:
    sys.exit(1)
if not (rebooted and os.environ.get("CHECK_STATUS") == "1"):
    sys.exit(0)

# Observer: after the reboot, confirm it joins WiFi and reaches the brokers.
import re
print("", flush=True)
print("  Checking WiFi and MQTT after reboot (up to ~2 minutes)...", flush=True)
time.sleep(5)
deadline = time.time() + 120
s = open_port(deadline)
if s is None:
    sys.exit(f"  Couldn't reopen {port} after reboot.")
while time.time() < deadline and not run(s, "ver", 2):
    pass

wifi = None
last_wifi = None
while time.time() < deadline:
    r = run(s, "get wifi.status", 3)
    if r:
        last_wifi = r
        if "IP:" in r:
            wifi = r
            break
    time.sleep(3)
if wifi is None:
    print(f"  WiFi: NOT connected. Last status: {last_wifi or '(no reply)'}")
    print("    Check that the network is 2.4 GHz, the password is right, and the node is in range.")
    print("    Fix it with 'set wifi.ssid <name>' / 'set wifi.pwd <password>' then 'reboot'.")
    s.close()
    sys.exit(3)
print(f"  WiFi: {wifi.lstrip('> ')}")

slots = []
while time.time() < deadline + 60:
    r = run(s, "get mqtt.status", 3)
    if r:
        slots = re.findall(r"(\d+): (\S+) \((\w+)\)", r)
        if slots and all(st == "ok" for _, _, st in slots):
            break
    time.sleep(3)
s.close()
if not slots:
    print("  MQTT: no broker status reported yet. Check later with 'get mqtt.status'.")
    sys.exit(4)
bad = 0
for num, name, st in slots:
    ok = st == "ok"
    bad += 0 if ok else 1
    print(f"  MQTT slot {num}: {name}  {'connected' if ok else 'NOT connected (' + st + ')'}")
sys.exit(4 if bad else 0)
SERIAL_EOF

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
export WIFI_SSID WIFI_PWD ADMIN_PWD
docker run --rm \
    -e WIFI_SSID \
    -e WIFI_PWD \
    -e ADMIN_PWD \
    -e EMBED_WIFI="$EMBED_WIFI" \
    -e ROLE="$ROLE" \
    -e IS_OBSERVER="$IS_OBSERVER" \
    -e NODE_NAME="${NODE_NAME:-}" \
    -e NODE_LAT="${NODE_LAT:-}" \
    -e NODE_LON="${NODE_LON:-}" \
    -e MQTT_PRESETS="$MQTT_PRESETS_STR" \
    -e MQTT_IATA="$MQTT_IATA" \
    -e MQTT_TZ="$MQTT_TZ" \
    -e BLE_PIN="$BLE_PIN" \
    -e ENV_NAME="$ENV_NAME" \
    -e OUTPUT_NAME="$OUTPUT_NAME" \
    -e LORA_FREQ="$LORA_FREQ" \
    -e LORA_BW="$LORA_BW" \
    -e LORA_SF="$LORA_SF" \
    -e FW_REPO="$FW_REPO" \
    -e FW_BRANCH="$FW_BRANCH" \
    -e MESHCORE_COMMIT="$MESHCORE_COMMIT" \
    -e HOST_UID="$(id -u)" \
    -e HOST_GID="$(id -g)" \
    -v "${ORIGINAL_PWD}:/output" \
    "$IMAGE_TAG"
export -n WIFI_SSID WIFI_PWD ADMIN_PWD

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
    if [[ "$ROLE" != "companion" ]]; then
        echo "  The name, admin password and radio settings are only defaults for a freshly"
        echo "  erased device; WiFi, repeat on/off and coding rate must be set from the CLI."
    fi
    echo
    echo -e "${GREEN}Done.${NC}"
    exit 0
fi

# usb_id PORT: print the vendor:product ID of the USB device behind a serial
# port (Linux sysfs), or nothing if it can't be determined.
usb_id() {
    local d
    d=$(readlink -f "/sys/class/tty/$(basename "$1")/device" 2>/dev/null) || return 0
    while [[ -n "$d" && "$d" != "/" ]]; do
        if [[ -f "$d/idVendor" && -f "$d/idProduct" ]]; then
            echo "$(<"$d/idVendor"):$(<"$d/idProduct")"
            return 0
        fi
        d=$(dirname "$d")
    done
}

echo
echo -e "${YELLOW}Detecting serial ports...${NC}"
PORTS=()
PORT_TAGS=()
HELTEC_PORTS=()
for p in /dev/ttyUSB* /dev/ttyACM* /dev/tty.usbserial* /dev/tty.usbmodem*; do
    [ -e "$p" ] || continue
    PORTS+=("$p")
    id=$(usb_id "$p")
    tag="${id:+  [USB $id]}"
    if [[ -n "$id" && " $BOARD_USB_IDS " == *" $id "* ]]; then
        tag="  <- looks like a ${BOARD_NAME}"
        HELTEC_PORTS+=("$p")
    fi
    PORT_TAGS+=("$tag")
done

if [ ${#PORTS[@]} -eq 0 ]; then
    echo -e "${RED}No serial ports detected. Is the device plugged in?${NC}"
    echo "  Firmware is still available at: ${ORIGINAL_PWD}/${OUTPUT_NAME}"
    exit 1
elif [ ${#HELTEC_PORTS[@]} -eq 1 ]; then
    FLASH_PORT="${HELTEC_PORTS[0]}"
    echo "  Found ${BOARD_NAME} on: $FLASH_PORT"
elif [ ${#PORTS[@]} -eq 1 ]; then
    FLASH_PORT="${PORTS[0]}"
    echo "  Auto-selected port: $FLASH_PORT"
else
    [ ${#HELTEC_PORTS[@]} -gt 1 ] && echo "  More than one port looks like a ${BOARD_NAME}."
    echo "  Available ports:"
    for i in "${!PORTS[@]}"; do
        echo "    $((i+1))) ${PORTS[$i]}${PORT_TAGS[$i]}"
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

# ---------------------------------------------------------------------------
# Repeater / observer: apply settings over the serial CLI
# ---------------------------------------------------------------------------
# Compiled-in values only seed a freshly erased device, so the settings are
# also sent over USB; that way they apply even if the old config was kept.
if [[ "$ROLE" != "companion" ]]; then
    CONFIG_CMDS="set name ${NODE_NAME}"$'\n'"password ${ADMIN_PWD}"
    if [[ -n "$NODE_LAT" ]]; then
        CONFIG_CMDS+=$'\n'"set lat ${NODE_LAT}"$'\n'"set lon ${NODE_LON}"
    fi
    CONFIG_CMDS+=$'\n'"set radio ${LORA_FREQ},${LORA_BW},${LORA_SF},${LORA_CR}"
    if [[ "$ROLE" == "observer" ]]; then
        CONFIG_CMDS+=$'\n'"set repeat off"
    else
        CONFIG_CMDS+=$'\n'"set repeat on"
    fi
    if [[ "$IS_OBSERVER" == "1" ]]; then
        CONFIG_CMDS+=$'\n'"set wifi.ssid ${WIFI_SSID}"$'\n'"set wifi.pwd ${WIFI_PWD}"
        CONFIG_CMDS+=$'\n'"set mqtt.iata ${MQTT_IATA}"
        # Clear every slot first: a preset can't be assigned while another slot holds it.
        for i in 1 2 3 4 5 6; do
            CONFIG_CMDS+=$'\n'"set mqtt${i}.preset none"
        done
        for i in "${!MQTT_PRESETS[@]}"; do
            CONFIG_CMDS+=$'\n'"set mqtt$((i+1)).preset ${MQTT_PRESETS[$i]}"
        done
        CONFIG_CMDS+=$'\n'"set timezone ${MQTT_TZ}"$'\n'"set bridge.enabled on"
    fi
    CONFIG_CMDS+=$'\n'"reboot"

    echo
    echo -e "${YELLOW}Applying settings over USB...${NC}"
    export CONFIG_CMDS
    CONFIG_RC=0
    docker run --rm \
        --entrypoint python3 \
        --device "${FLASH_PORT}:${FLASH_PORT}" \
        -e CONFIG_CMDS \
        -e CHECK_STATUS="$IS_OBSERVER" \
        "$IMAGE_TAG" \
        /serial_config.py "$FLASH_PORT" || CONFIG_RC=$?
    case "$CONFIG_RC" in
        0)
            if [[ "$IS_OBSERVER" == "1" ]]; then
                echo -e "${GREEN}  Settings applied. The observer is on WiFi and uploading.${NC}"
            else
                echo -e "${GREEN}  Settings applied; the device is rebooting.${NC}"
            fi
            ;;
        3)
            echo -e "${RED}  Settings applied, but the observer did not join WiFi (see above).${NC}"
            ;;
        4)
            echo -e "${YELLOW}  Settings applied and WiFi is up, but not every broker connected yet.${NC}"
            echo "  Brokers can take a few minutes; re-check with 'get mqtt.status'."
            ;;
        *)
            echo -e "${RED}  Some settings may not have been applied (see above).${NC}"
            echo "  Connect a serial terminal at 115200 baud (or use the web config tool)"
            echo "  and run the failed commands by hand, then 'reboot'."
            ;;
    esac
    export -n CONFIG_CMDS
    unset CONFIG_CMDS
fi

echo
if [[ "$ENV_SUFFIX" == "companion_radio_ble" ]]; then
    if [[ -n "$BLE_PIN" ]]; then
        echo "  Bluetooth: pair using PIN ${BLE_PIN}."
    else
        echo "  Bluetooth: pair using the PIN shown on the device's screen."
    fi
fi
if [[ "$ROLE" == "companion" && "$NEED_WIFI" == "1" ]]; then
    echo "  WiFi:      once it joins your network, connect over TCP to the device's IP, port 5000."
fi
if [[ "$ROLE" != "companion" ]]; then
    echo "  Manage it remotely from the MeshCore app: find \"${NODE_NAME}\" and log in with your admin password."
fi
if [[ "$IS_OBSERVER" == "1" ]]; then
    echo "  Observer:  once on WiFi it uploads to ${MQTT_PRESETS_STR// /, } as region ${MQTT_IATA}."
    echo "             Check with 'get wifi.status' and 'get mqtt.status' on the serial console."
fi
echo
echo -e "${GREEN}Done.${NC}"
