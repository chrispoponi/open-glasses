# Open Smart Glasses (Pure Swift iOS + Self-Hosted Private AI Bridge)

A **100% local, privacy-first** native iOS SwiftUI companion app and optional self-hosted AI bridge for compatible `FEA8` BLE smart glasses (such as VisionRay Flow Lite and compatible M02S/Cyan-chipset frames) — with **zero closed-source vendor SDKs** and **zero third-party cloud telemetry**.

## What Makes This Different
- **Zero Vendor Binary SDKs:** Built 100% in pure native Swift `CoreBluetooth` + `NEHotspotConfiguration` + local HTTP. No closed-source frameworks, no foreign cloud logins, no tracking.
- **Local-First Hardware Mode (No Sign-In Needed):** Tap **Continue in Local Glasses Mode** on launch to pair glasses over BLE, check battery & media counts, trigger remote photos/videos/audio memos, and download full-resolution files over the glasses' local Wi-Fi AP straight into Apple Photos.
- **MTU-Safe BLE Framing:** Implements 4-byte-aligned CoreBluetooth MTU chunking (`.withResponse`) so long commands such as `WifiCtrl` never silently drop on iOS.
- **Direct-From-iPhone BYO-AI (No Computer Required):** Pick **Anthropic Claude**, **OpenAI**, **Google Gemini**, **OpenRouter**, or **Local LAN Ollama / LM Studio** directly inside the iOS app. API keys stay encrypted in Apple Keychain on your iPhone and talk directly to your chosen provider (including Snap & Ask Vision).
- **Optional Self-Hosted AI Bridge (`bridge/`):** Power users can point the app to their own Mac/Linux/Raspberry Pi bridge (`open_glasses_bridge.py`) with native **Claude**, **OpenAI**, **Gemini**, **OpenRouter**, and **Ollama** support plus Edge-TTS.
- **Multi-Profile Isolation:** Built-in isolated profile slots (`Primary`, `Profile 2`, `Profile 3`) with separate local photo/video galleries, Keychain Face ID unlock, and isolated server sessions.

## Quick Start

### 1. Run the Optional Self-Hosted AI Bridge (2 minutes)
```bash
cd bridge
cp .env.example .env
# Edit .env with your LLM_API_KEY (or Ollama URL) and custom passwords
pip install -r requirements.txt
python3 open_glasses_bridge.py
```

### 2. Build the Native iOS App in Xcode
1. Open `ios-app/OpenGlasses.xcodeproj` in Xcode.
2. Select the `OpenGlasses` target → **Signing & Capabilities**:
   - Set your **Team** and your own unique **Bundle Identifier** (e.g. `com.yourname.openglasses`).
   - Ensure **Hotspot Configuration** and **Access Wi-Fi Information** capabilities are enabled (for direct local glasses Wi-Fi photo/video sync).
3. Build and run directly onto your iPhone.

## Hardware Protocol Notes (Compatible `FEA8` BLE Glasses)
- **BLE Service:** `FEA8` (pure CoreBluetooth, zero vendor frameworks)
- **Local Wi-Fi Sync:** Triggers glasses AP mode (`RunningStatus` `fileSync=true` + 5s `hostapd` settle delay) and pulls media directly over local HTTP (`192.168.x.x`) straight to iPhone storage and Apple Photos.
- **Classic Bluetooth Audio:** Pair your frames in iOS **Settings → Bluetooth** for hands-free speaker/mic routing while the app handles BLE control in parallel.

## License
Licensed under **GNU AGPLv3** — free and open source for everyone with compatible smart glasses; derivative works and modified hosted bridges must remain open source under AGPLv3.
