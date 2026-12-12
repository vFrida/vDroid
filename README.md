# vDroid

[English](README.md) | [简体中文](README.zh-CN.md)

vDroid is a native macOS app (~3 MB, **zero external dependencies**) that runs
UTM/QEMU Android 16 images (e.g. EvolutionX 16 `virtio_arm64`) inside a single
window using **Apple `Virtualization.framework`** (`VZVirtualMachine`).

It requires **no QEMU, no `dbus-daemon`, no Homebrew, and no VNC**:

- **Pure-Swift `Qcow2Converter`**: converts `.qcow2` disks from `UTM-VM-*.zip` archives into APFS sparse `.raw` images on import
- **Native `VZVirtualMachineView`**: hardware-accelerated display, mouse/trackpad/keyboard input, pause/resume, and screenshots
- **Built-in ADB forwarding**: discovers the VM's `vmnet` IP and forwards `127.0.0.1:<adbPort>` → `<vmIP>:5555` via Apple `Network.framework`
- **APFS copy-on-write snapshots**: instant disk clones via `clonefile()` plus live RAM+CPU state via `saveMachineStateTo` / `restoreMachineStateFrom`
- **Native virtio peripherals**: `virtio-gpu` (1–4 scanouts), `virtio-sound` (CoreAudio), `virtiofs` shared folders, `virtio-console` serial log, and memory ballooning

> Status: **v0.2.0 — Pure Swift Apple `Virtualization.framework`**. Zero third-party libraries; `vDroid.app` is ~3 MB (`vDroid-0.2.0.dmg` ~2.1 MB).

## Features

- Single-window embedded display (no QEMU cocoa window, no VNC)
- Shared-memory scanout via `ScanoutMap` / `UpdateMap` (mmap of a memfd passed
  over D-Bus), rendered at up to 30 fps
- Private `dbus-daemon` session bus per VM
- QEMU lifecycle over QMP: start, stop, reset, query-status
- Keyboard / mouse / wheel input mapped to QMP `input-send-event`
  (absolute pointer via `usb-tablet`)
- `.utm` image picker with persisted selection and auto-discovery
- Live log pane plus on-disk logs

## How it works

```
vDroid.app (SwiftUI)
├─ VMManager               lifecycle, QEMU/dbus processes, logs
├─ QmpClient               Unix socket + JSON, serialized with a lock
├─ DisplayBridge           D-Bus frames -> CGImage (throttled to 30 fps)
├─ VMDisplayView           NSView rendering + input capture
├─ InputController         AppKit events -> QMP input events
│    └─ KeycodeMap         macOS keycode -> QEMU qcode
└─ CDBusDisplay (C/GDBus)  org.qemu.Display1.Listener + Listener.Unix.Map
```

Startup sequence:

1. Create a private session bus: `dbus-daemon --session --address=unix:path=<bus.sock>`
2. Launch QEMU with `-display dbus,addr=unix:path=<bus.sock>,gl=off` and
   `-qmp unix:<qmp.sock>,server=on,wait=off`
3. Connect QMP, wait for `running`
4. Register the display listener over the bus; QEMU calls `ScanoutMap(fd, ...)`
5. `mmap` the scanout buffer and blit dirty regions to the window

## Requirements

- macOS 14 or newer, **Apple Silicon**
- To build from source: Xcode Command Line Tools / Swift 5.9+ (no Homebrew packages required!)

## Build

```sh
cd mac
./build.sh                        # release .app -> mac/build/vDroid.app (~3 MB)
./build.sh --dmg                  # also create drag-to-Applications build/vDroid-0.2.0.dmg (~2.1 MB)
./build.sh --debug                # debug build
./build.sh --sign "Developer ID Application: ..."
./scripts/notarize.sh --sign "Developer ID Application: ..." --profile "vdroid-notary"
```

`build.sh` compiles the pure-Swift package, copies `AppIcon.icns`, signs with
`com.apple.security.virtualization` (plus Hardened Runtime for real Developer IDs),
and verifies the bundle with `codesign --verify --deep --strict`.

## Run

GUI:

1. Launch `vDroid.app`
2. Click **Import .zip…** (or drag and drop a `UTM-VM-*.zip` / `.utm` bundle onto the window), configure CPU/RAM/display/ports, and create the Android environment
3. Click **Start**

Auto-start the last selected VM from the command line:

```sh
open ./mac/build/vDroid.app --args --autostart
```

Managed environments are stored in `~/Library/Application Support/vDroid/VMs/`.

### VM image format

A UTM-style bundle:

```
VM.utm/
├─ config.plist        # optional metadata
└─ Data/
   ├─ vda.qcow2        # system / userdata
   ├─ vdb.qcow2        # secondary disk
   └─ efi_vars.fd      # UEFI variables
```

### Default VM configuration

- `-machine virt -accel hvf -cpu host`
- 2 GB RAM, 4 vCPU (see `VMConfig` in `VMManager.swift`)
- virtio-blk (vda boot, vdb data), virtio-net (user NAT), virtio-rng, virtio-gpu-pci
- Intel HDA audio, USB 3.0 xHCI with tablet/keyboard/mouse
- ADB forwarded to `127.0.0.1:5556`, fastboot to `127.0.0.1:5557`
- Serial console log: `<tmp>/vDroid-<vm>/serial.log`

## Runtime files

- State/logs: `~/Library/Application Support/vDroid/<vm>/`
  (`vdroid.log`, `qemu.log`, `dbus.log`)
- Sockets and serial: `$(getconf DARWIN_USER_TEMP_DIR)/vDroid-<vm>/`
  (`bus.sock`, `qmp.sock`, `serial.log`)

## Booting straight into the system (no GRUB menu)

Some virtio Android images show a GRUB menu before boot. To boot directly into
the system, set `timeout=0` for the normal-boot branch in the ESP's
`/boot/grub/grub.cfg`:

```
else
    # Normal boot
    set default=$grub_android_default
    set timeout=0
fi
```

Mount the image's EFI partition, edit that block, repack, and keep a backup of
the original disk image. Recovery/bootonce branches can be left unchanged.

## Current limitations

- Rendering is CPU-side `CGImage` blitting, not Metal (Phase 2)
- No touch (`mtt`), clipboard, snapshots, shared folders, or multi-display yet
- Homebrew QEMU has no `virtio-gpu-gl`; images must use software rendering
  (SwiftShader) with `virtio-gpu-pci`
- QEMU's QMP socket is single-client, so external tools cannot attach while
  vDroid owns it
- Qt/GTK D-Bus audio and clipboard listeners are not implemented

## Roadmap

| Phase | Scope | State |
|---|---|---|
| 0 | Private dbus + D-Bus display spike | done |
| 1 | Swift app, QMP, lifecycle, embedded display, input | done (MVP) |
| 2 | Dirty-rect + Metal, Retina, fullscreen, serial UI, screenshots | in progress |
| 3 | Audio, clipboard, snapshots, shared folders | planned |
| 4 | dylib/QEMU bundling, signing, notarization, DMG, updates | planned |

## Repository layout

```
Plan.md                     design and milestones
mac/
├─ Package.swift            Swift package (executable + C target)
├─ build.sh                 build / bundle / sign / DMG
├─ Sources/CDBusDisplay/    C/GDBus display listener
└─ Sources/vDroid/       SwiftUI app
   ├─ App/                  entry point
   ├─ VM/                   VMManager, QmpClient
   ├─ Display/              DisplayBridge, VMDisplayView
   ├─ Input/                InputController, KeycodeMap
   └─ UI/                   ContentView
```
