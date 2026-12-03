<p align="center">
  <img src="docs/icon.png" width="96" height="96" alt="Henge Remastered">
</p>

<h1 align="center">Henge Remastered</h1>

<p align="center"><b>Real macOS. On your iPhone.</b></p>

<p align="center">
  Download Apple’s restore image · install on-device · boot into a Mac<br>
  No QEMU. No Mac required. Own JIT + Metal GPU.
</p>

<p align="center">
  <a href="https://github.com/GoldensHQ/HengeRemastered/releases/tag/0.3.0-beta.2"><img src="https://img.shields.io/badge/beta-0.3.0--beta.2-ff4d6d?style=for-the-badge&labelColor=111111" alt="Beta 0.3.0-beta.2"></a>
  <a href="https://github.com/GoldensHQ/HengeRemastered/releases"><img src="https://img.shields.io/github/downloads/GoldensHQ/HengeRemastered/total?style=for-the-badge&color=2E6BFF&labelColor=111111" alt="Downloads"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--2.0--or--later-2E6BFF?style=for-the-badge&labelColor=111111" alt="GPL-2.0-or-later"></a>
</p>

<p align="center">
  <a href="https://github.com/GoldensHQ/HengeRemastered/releases/tag/0.3.0-beta.2"><b>Get the beta</b></a>
  ·
  <a href="#install">Install</a>
  ·
  <a href="docs/architecture.md">How it works</a>
  ·
  <a href="#building">Build</a>
</p>

<p align="center">
  <a href="https://github.com/GoldensHQ/HengeRemastered/releases/tag/0.3.0-beta.2">
    <img src="docs/previews/0.3.0-beta.2.svg" width="720" alt="Henge Remastered 0.3.0-beta.2">
  </a>
</p>

<p align="center">
  <img src="Screenshots/ipad.jpg" width="720" alt="Discord running on an iPad through Henge Remastered">
</p>

<p align="center"><sub>iPhone 17 Pro → lock screen in ~15s. Discord installs, opens, logs in.</sub></p>

---

## Why it hits different

| | |
|---|---|
| **Own emulator** | arm64 JIT, MMU, devices — not Virtualization.framework, not QEMU |
| **Install on the phone** | Apple restore image → restored like a real Mac. Nothing decrypted or patched |
| **Metal graphics** | Virtual GPU → Metal. Safari, Discord, Electron apps draw |
| **Trackpad mode** | Screen = Magic Trackpad 2. Volume up/down = click / right-click |
| **Keyboard + mouse** | Magic Keyboard / BT gear on iPad drives the Mac straight |
| **Rosetta 2** | x86_64 apps on FEAT_AFP chips — [setup notes](docs/rosetta.md) |
| **USB-C display** | Mac on the monitor, trackpad stays on the device |
| **Share stuff** | Clipboard + shared folder in Files ↔ Mac |

---

## Install

1. Grab **`Henge.ipa`** or **`Henge.tipa`** from the [beta release](https://github.com/GoldensHQ/HengeRemastered/releases/tag/0.3.0-beta.2)
2. Sideload with **SideStore / AltStore**, or install `.tipa` with **TrollStore / TrollStore Lite**
3. Optional SideStore/AltStore source:  
   `https://raw.githubusercontent.com/GoldensHQ/HengeRemastered/main/repo.json`
4. Turn on **JIT**, open **Install**, pick a macOS, keep the app open (and preferably plugged in)

**Needs:** iOS / iPadOS **17+**, **A14 / M1** or newer.

| | |
|---|---|
| **JIT** | StikDebug, TrollStore / Lite, jailbreak, or built-in StikJIT (iOS 26+) |
| **Storage** | ~43 GB for Sequoia (17 GB download + 26 GB Mac) |
| **RAM for Mac** | 4 / 6 / 8 GB — sign with increased-memory entitlement if you can |

**macOS picks:** Sequoia 15.6.1 · Tahoe 26.6.2 · macOS 27.2 · Sonoma 14.6.1 · Ventura 13.6  
Sonoma / Ventura = smaller downloads if you’re tight on space. Monterey installs but never reaches the desktop — not offered yet.

<p align="center">
  <img src="Screenshots/macs.png" width="220" alt="Macs">
  &nbsp;
  <img src="Screenshots/trackpad.png" width="220" alt="Trackpad">
  &nbsp;
  <img src="Screenshots/install.png" width="220" alt="Install macOS">
</p>

---

## Share with the Mac

Once per Mac:

1. Open Terminal on the Mac  
2. In Henge → Details → **Type the Set Up Command**  
3. Press Return · Allow `henge-agent` + local network  
4. Mac keyboard layout must be **U.S.**

`~/Henge` on the Mac = **Files → Henge → Shared**. Clipboard goes both ways.

---

## Known limits

- Apple Account sign-in inside macOS fails verification  
- Graphics solid on system apps, Chrome, Firefox, VS Code, Discord — others may glitch  
- Sonoma dynamic wallpaper can freeze the screen (open any app to unstick)  
- First minutes after login feel slow while macOS finishes booting  
- One Mac per app launch — quit & reopen to start another  
- Emulation ≠ a real Mac. It’s slower. That’s the trade.

---

## Building

Latest builds: [Releases](https://github.com/GoldensHQ/HengeRemastered/releases). `main` moves fast between tags.

Mac + **Xcode 26+**, plus `xcodegen`, `meson`, `ninja`, `pkg-config`, `cmake`, and Rust with `aarch64-apple-ios`:

```bash
brew install xcodegen meson ninja pkg-config cmake rust
ios/scripts/fetch_deps.sh
tools/build_ios_restore.sh
make ios-lib
ios/scripts/package_ipa.sh
```

`fetch_deps.sh` builds libffi / glib / StikJIT / pairing into `ios/deps/` — no [Husk](https://github.com/Leviidev/Husk) checkout.  
`package_ipa.sh` → `~/Desktop/Henge.ipa` · `--trollstore` → `Henge.tipa`.

`make` / `make test` for the Mac engine. Linux cross-build: [tools/xtool/README.md](tools/xtool/README.md).

---

## Licence

**GPL-2.0-or-later.** Ships with usbmuxd + Husk code → combined GPL work. No App Store. Details: [docs/licensing.md](docs/licensing.md).

macOS and the Mac boot ROM are Apple’s — Henge downloads them from Apple at install time.
