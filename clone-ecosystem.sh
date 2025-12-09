#!/bin/bash
# Open Home Foundation Ecosystem Clone Script
# This script clones the comprehensive Home Assistant / Open Home Foundation ecosystem
# for use as an enterprise-like test codebase

# Continue on errors - some repos may not exist or be renamed
# set -e

BASE_DIR="$(pwd)"
HA_ORG="https://github.com/home-assistant"
ADDONS_ORG="https://github.com/hassio-addons"
ESPHOME_ORG="https://github.com/esphome"
MUSIC_ASSISTANT_ORG="https://github.com/music-assistant"
HACS_ORG="https://github.com/hacs"
RHASSPY_ORG="https://github.com/rhasspy"
OHF_VOICE_ORG="https://github.com/OHF-Voice"
ZIGPY_ORG="https://github.com/zigpy"
ZWAVE_ORG="https://github.com/zwave-js"
IMPROV_ORG="https://github.com/improv-wifi"
NABUCASA_ORG="https://github.com/NabuCasa"

# Color output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

clone_repo() {
    local org_url=$1
    local repo=$2
    local target_dir=$3

    if [ -d "$target_dir/$repo" ]; then
        echo -e "${YELLOW}[SKIP]${NC} $repo already exists"
    else
        echo -e "${GREEN}[CLONE]${NC} $org_url/$repo.git -> $target_dir/$repo"
        git clone --depth 1 "$org_url/$repo.git" "$target_dir/$repo" 2>/dev/null || {
            echo -e "${RED}[FAIL]${NC} Could not clone $repo"
            return 1
        }
    fi
}

echo "=========================================="
echo "Open Home Foundation Ecosystem Clone"
echo "=========================================="
echo ""

# Create directory structure
mkdir -p "$BASE_DIR"/{core-platform,frontend,infrastructure,addons-official,addons-community,esphome,music-assistant,voice-ai,connectivity,community-tools,external-collab}

# ==========================================
# CORE PLATFORM (Python backend)
# ==========================================
echo ""
echo ">>> Core Platform (Python)"
cd "$BASE_DIR/core-platform"
for repo in core supervisor architecture python-matter-server; do
    clone_repo "$HA_ORG" "$repo" "$BASE_DIR/core-platform"
done

# ==========================================
# FRONTEND (TypeScript/JavaScript)
# ==========================================
echo ""
echo ">>> Frontend (TypeScript/JavaScript)"
cd "$BASE_DIR/frontend"
for repo in frontend android iOS; do
    clone_repo "$HA_ORG" "$repo" "$BASE_DIR/frontend"
done

# ==========================================
# INFRASTRUCTURE AS CODE
# ==========================================
echo ""
echo ">>> Infrastructure (Buildroot/Docker/Shell)"
cd "$BASE_DIR/infrastructure"
for repo in operating-system plugin-observer builder alerts version home-assistant.io; do
    clone_repo "$HA_ORG" "$repo" "$BASE_DIR/infrastructure"
done

# ==========================================
# OFFICIAL ADD-ONS
# ==========================================
echo ""
echo ">>> Official Add-ons"
cd "$BASE_DIR/addons-official"
for repo in addons cli brands intents developers.home-assistant; do
    clone_repo "$HA_ORG" "$repo" "$BASE_DIR/addons-official"
done

# ==========================================
# COMMUNITY ADD-ONS (hassio-addons org)
# ==========================================
echo ""
echo ">>> Community Add-ons (hassio-addons)"
cd "$BASE_DIR/addons-community"
for repo in repository addon-vscode addon-ssh addon-node-red addon-grafana addon-influxdb addon-portainer addon-nginx-proxy-manager addon-mqtt addon-mariadb addon-appdaemon addon-glances addon-zerotier addon-jupyter addon-log-viewer addon-wireguard; do
    clone_repo "$ADDONS_ORG" "$repo" "$BASE_DIR/addons-community"
done

# ==========================================
# ESPHOME ECOSYSTEM (Python/C++)
# ==========================================
echo ""
echo ">>> ESPHome Ecosystem (Python/C++)"
cd "$BASE_DIR/esphome"
for repo in esphome esphome-docs esp-web-tools firmware feature-requests; do
    clone_repo "$ESPHOME_ORG" "$repo" "$BASE_DIR/esphome"
done

# ==========================================
# MUSIC ASSISTANT (Python)
# ==========================================
echo ""
echo ">>> Music Assistant (Python)"
cd "$BASE_DIR/music-assistant"
for repo in server frontend hass-music-assistant; do
    clone_repo "$MUSIC_ASSISTANT_ORG" "$repo" "$BASE_DIR/music-assistant"
done

# ==========================================
# VOICE & AI (Python/C++)
# ==========================================
echo ""
echo ">>> Voice & AI Projects"
cd "$BASE_DIR/voice-ai"

# Rhasspy organization
for repo in piper wyoming wyoming-satellite wyoming-faster-whisper wyoming-openwakeword rhasspy3; do
    clone_repo "$RHASSPY_ORG" "$repo" "$BASE_DIR/voice-ai"
done

# OHF-Voice organization
for repo in micro-wake-word hassil speech-to-phrase linux-voice-assistant; do
    clone_repo "$OHF_VOICE_ORG" "$repo" "$BASE_DIR/voice-ai"
done

# ==========================================
# CONNECTIVITY STANDARDS (Python/TypeScript)
# ==========================================
echo ""
echo ">>> Connectivity Standards"
cd "$BASE_DIR/connectivity"

# Zigpy ecosystem
for repo in zigpy zigpy-znp zigpy-deconz zigpy-xbee zigpy-zigate zha-device-handlers; do
    clone_repo "$ZIGPY_ORG" "$repo" "$BASE_DIR/connectivity"
done

# Z-Wave JS
for repo in node-zwave-js zwave-js-ui; do
    clone_repo "$ZWAVE_ORG" "$repo" "$BASE_DIR/connectivity"
done

# Improv Wi-Fi
for repo in sdk-android sdk-ios sdk-js; do
    clone_repo "$IMPROV_ORG" "$repo" "$BASE_DIR/connectivity"
done

# ==========================================
# COMMUNITY TOOLS
# ==========================================
echo ""
echo ">>> Community Tools"
cd "$BASE_DIR/community-tools"

# HACS
for repo in integration frontend documentation default; do
    clone_repo "$HACS_ORG" "$repo" "$BASE_DIR/community-tools"
done

# Nabu Casa
for repo in hass-nabucasa snitun; do
    clone_repo "$NABUCASA_ORG" "$repo" "$BASE_DIR/community-tools"
done

# ==========================================
# EXTERNAL COLLABORATIONS (Independent developers funded by OHF)
# ==========================================
echo ""
echo ">>> External Collaborations"
cd "$BASE_DIR/external-collab"

# WLED - Christian Schwinne (Aircoookie)
clone_repo "https://github.com/Aircoookie" "WLED" "$BASE_DIR/external-collab"

# Zigbee2MQTT - Koen Kanters
clone_repo "https://github.com/Koenkk" "zigbee2mqtt" "$BASE_DIR/external-collab"
clone_repo "https://github.com/Koenkk" "zigbee-herdsman" "$BASE_DIR/external-collab"
clone_repo "https://github.com/Koenkk" "zigbee-herdsman-converters" "$BASE_DIR/external-collab"

echo ""
echo "=========================================="
echo "Clone complete!"
echo "=========================================="

# Count repos
REPO_COUNT=$(find "$BASE_DIR" -maxdepth 2 -type d -name ".git" | wc -l | tr -d ' ')
echo "Total repositories cloned: $REPO_COUNT"
echo ""
echo "Directory structure:"
echo "  core-platform/     - Home Assistant Core, Supervisor (Python)"
echo "  frontend/          - Web, Android, iOS apps (TS/Swift/Kotlin)"
echo "  infrastructure/    - OS, Builder, CI/CD (Buildroot/Docker)"
echo "  addons-official/   - Official add-ons and resources"
echo "  addons-community/  - Community add-ons (hassio-addons)"
echo "  esphome/           - ESPHome ecosystem (Python/C++)"
echo "  music-assistant/   - Music Assistant (Python)"
echo "  voice-ai/          - Voice assistants: Piper, Wyoming, Rhasspy (Python/C++)"
echo "  connectivity/      - Zigpy, Z-Wave JS, Improv Wi-Fi (Python/TS)"
echo "  community-tools/   - HACS, Nabu Casa libraries"
echo "  external-collab/   - WLED, Zigbee2MQTT (C++/TS)"
