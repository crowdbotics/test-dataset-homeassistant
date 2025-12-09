# Open Home Foundation Ecosystem - Enterprise Test Dataset

A comprehensive collection of the **Open Home Foundation (OHF)** ecosystem repositories, assembled as an enterprise-like test codebase for research, tooling development, and understanding complex multi-repo software systems.

## Why This Dataset?

Finding an OSS codebase that resembles a real enterprise application is challenging. Most open source projects are:
- Single repos with one primary language
- Artificially organized for educational purposes
- Too small to represent enterprise complexity

The **Open Home Foundation ecosystem** is different:

- **Exactly the complexity you want**: "Holy shit what have I gotten into"
- **Real enterprise patterns**: Multiple teams, different tech stacks, organic growth over 10+ years
- **Not artificially complex**: Grew into complexity naturally like real companies do
- **Multiple layers**: OS → Supervisor → Core → Frontend → Integrations → Add-ons
- **Hard to grok**: You cannot understand the full system without tooling
- **Active development**: Still rapidly evolving, not ossified

This mirrors the complexity found in enterprises like Workday, Salesforce, banks, and insurance companies.

## Codebase Statistics

| Metric | Value |
|--------|-------|
| **Total Repositories** | 69 |
| **Total Lines of Code** | **6,710,441** |
| **Total Files** | 55,897 |
| **Languages** | 60+ |
| **Estimated Dev Cost** | $281.6 million |
| **Size on Disk** | ~320 MB |

### Lines of Code by Component

| Directory | Files | Total Lines | Code Lines | Description |
|-----------|-------|-------------|------------|-------------|
| `core-platform/` | 23,139 | 3,765,946 | 3,152,826 | Home Assistant Core, Supervisor (Python) |
| `connectivity/` | 4,765 | 819,713 | 722,332 | Zigpy, Z-Wave JS, Improv Wi-Fi (Python/TS) |
| `frontend/` | 5,164 | 723,526 | 643,127 | Web, Android, iOS apps (TS/Swift/Kotlin) |
| `esphome/` | 8,029 | 709,090 | 568,337 | ESPHome ecosystem (Python/C++) |
| `infrastructure/` | 3,154 | 624,519 | 539,326 | OS, Builder, CI/CD (Buildroot/Docker) |
| `external-collab/` | 1,303 | 490,289 | 400,593 | WLED, Zigbee2MQTT (C++/TS) |
| `addons-official/` | 6,981 | 321,961 | 280,022 | Official add-ons and resources |
| `music-assistant/` | 890 | 231,178 | 192,932 | Music Assistant (Python) |
| `voice-ai/` | 867 | 140,229 | 101,914 | Piper, Wyoming, Rhasspy (Python/C++) |
| `community-tools/` | 1,035 | 73,661 | 62,301 | HACS, Nabu Casa libraries |
| `addons-community/` | 568 | 54,518 | 46,591 | Community add-ons (hassio-addons) |

### Language Distribution (Top 10)

| Language | Files | Code Lines |
|----------|-------|------------|
| Python | 19,614 | 2,799,993 |
| JSON | 9,163 | 1,114,996 |
| TypeScript | 4,123 | 891,931 |
| Markdown | 4,625 | 738,487 |
| YAML | 9,906 | 331,291 |
| C++ | 1,268 | 213,213 |
| C Header | 1,371 | 116,169 |
| Swift | 848 | 99,470 |
| Kotlin | 901 | 89,414 |
| JavaScript | 688 | 58,826 |

## Enterprise Characteristics

### Multiple Languages & Stacks

- **Python**: Core platform, integrations, voice AI, connectivity drivers
- **TypeScript/JavaScript**: Web frontend, React Native, Node.js services
- **Swift**: iOS companion app
- **Kotlin**: Android companion app
- **C/C++**: ESPHome firmware, WLED, voice models (Piper)
- **Go**: Plugin observer, some tooling
- **Shell/Bash**: Build scripts, infrastructure
- **Buildroot**: Custom Linux OS

### Infrastructure-as-Code

- **Operating System**: Custom Linux distribution using Buildroot
- **Container Orchestration**: Docker-based supervisor managing add-ons
- **CI/CD**: GitHub Actions across all repos
- **Release Management**: Semantic versioning, changelogs, release automation

### Cross-Repo Dependencies

```
                    ┌─────────────────┐
                    │  Operating      │
                    │  System         │
                    │  (Buildroot)    │
                    └────────┬────────┘
                             │
                    ┌────────▼────────┐
                    │  Supervisor     │
                    │  (Python)       │
                    └────────┬────────┘
                             │
        ┌────────────────────┼────────────────────┐
        │                    │                    │
┌───────▼───────┐   ┌────────▼────────┐   ┌──────▼──────┐
│    Core       │   │    Add-ons      │   │  Frontend   │
│   (Python)    │   │   (Various)     │   │    (TS)     │
└───────┬───────┘   └────────┬────────┘   └─────────────┘
        │                    │
        │           ┌────────┴────────────┐
        │           │                     │
┌───────▼───────┐   │             ┌───────▼───────┐
│ Integrations  │   │             │   Voice AI    │
│ (2000+ total) │   │             │ Piper/Wyoming │
└───────┬───────┘   │             └───────────────┘
        │           │
┌───────▼───────┐   │
│ Connectivity  │◄──┘
│ Zigpy/Z-Wave  │
└───────┬───────┘
        │
┌───────▼───────┐
│   Devices     │
│ ESPHome/WLED  │
└───────────────┘
```

### Multiple Teams & Organizations

This dataset spans code from:

- **Home Assistant Core Team** (Nabu Casa employees)
- **ESPHome Team**
- **Music Assistant Team**
- **Rhasspy/Voice Team** (Michael Hansen)
- **Z-Wave JS** (Dominic Griesel)
- **Zigbee2MQTT** (Koen Kanters)
- **WLED** (Christian Schwinne)
- **HACS Community**
- **Hundreds of integration contributors**

## Directory Structure

```
.
├── core-platform/           # Home Assistant Core, Supervisor, Architecture
│   ├── core/               # Main HA platform (Python)
│   ├── supervisor/         # Container management (Python)
│   └── architecture/       # ADRs and design docs
│
├── frontend/               # User interfaces
│   ├── frontend/          # Web UI (TypeScript/Polymer)
│   ├── android/           # Android app (Kotlin)
│   └── iOS/               # iOS app (Swift)
│
├── infrastructure/         # Platform infrastructure
│   ├── operating-system/  # Custom Linux OS (Buildroot)
│   ├── builder/           # CI/CD build system
│   ├── version/           # Version management
│   └── home-assistant.io/ # Documentation website
│
├── addons-official/        # Official add-ons
│   ├── addons/            # Official add-on repository
│   ├── cli/               # Command line interface
│   ├── brands/            # Brand assets
│   └── intents/           # Voice intent definitions
│
├── addons-community/       # Community add-ons (hassio-addons)
│   ├── addon-vscode/      # VS Code in browser
│   ├── addon-node-red/    # Node-RED automation
│   ├── addon-grafana/     # Grafana dashboards
│   └── ...                # Many more
│
├── esphome/               # ESPHome ecosystem
│   ├── esphome/           # Core platform (Python/C++)
│   ├── esphome-docs/      # Documentation
│   └── esp-web-tools/     # Browser flashing (TS)
│
├── music-assistant/       # Music Assistant
│   ├── server/            # Backend (Python)
│   ├── frontend/          # Web UI
│   └── hass-music-assistant/  # HA integration
│
├── voice-ai/              # Voice assistant projects
│   ├── piper/             # Neural TTS (C++)
│   ├── wyoming/           # Voice protocol (Python)
│   ├── wyoming-satellite/ # Satellite devices
│   ├── rhasspy3/          # Offline voice assistant
│   └── micro-wake-word/   # Wake word detection
│
├── connectivity/          # Protocol implementations
│   ├── zigpy/             # Zigbee stack (Python)
│   ├── node-zwave-js/     # Z-Wave driver (TS)
│   ├── zwave-js-ui/       # Z-Wave UI
│   └── zha-device-handlers/  # Zigbee quirks
│
├── community-tools/       # Community projects
│   ├── integration/       # HACS integration
│   ├── hass-nabucasa/     # Cloud services
│   └── snitun/            # Secure tunneling
│
└── external-collab/       # External collaborations
    ├── WLED/              # LED controller (C++)
    ├── zigbee2mqtt/       # Zigbee bridge (TS)
    ├── zigbee-herdsman/   # Zigbee library
    └── zigbee-herdsman-converters/
```

## Clone Script

To reproduce this dataset:

```bash
./clone-ecosystem.sh
```

The script clones repositories with `--depth 1` for efficiency (~320MB total).

## Use Cases

- **Code search tooling**: Test against real-world multi-language complexity
- **Dependency analysis**: Map cross-repo relationships
- **AI/ML training**: Large, diverse, well-documented codebase
- **Architecture research**: Study organic growth patterns
- **Integration testing**: Verify tools work across languages/frameworks
- **Documentation generation**: Test doc tools against varied codebases

## About the Open Home Foundation

The [Open Home Foundation](https://www.openhomefoundation.org/) is a non-profit organization that owns and governs over **250 open source projects, standards, drivers, and libraries**. It was created to ensure smart home technology remains open, private, and sustainable.

Key facts:
- **2 million+ homes** using OHF technologies
- **56 full-time staff** working on open home projects
- **Commercial partner**: Nabu Casa (funding development)
- **Founded**: 2024 (formalizing years of collaboration)

## License

Each repository retains its original license. Most are Apache 2.0 or MIT. See individual repos for details.

---

*Generated: December 2025*
