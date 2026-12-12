# vDroid

[English](README.md) | [简体中文](README.zh-CN.md)

vDroid is a native macOS app that runs existing UTM/QEMU Android images
(e.g. an Android 16 / EvolutionX 16 virtio image) inside a single window,
without a separate QEMU window and without a VNC client.

It drives QEMU through official interfaces only:

- **QMP** (JSON over a Unix socket) for lifecycle and input
- **QEMU D-Bus display** (`org.qemu.Display1`) for shared-memory scanout

> Status: **Phase 1 MVP**. Embedded display, boot/stop/reset, image selection
> and keyboard/mouse/wheel input work. Metal rendering, snapshots, audio UI,
> clipboard and distribution packaging are still in progress.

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
- Xcode Command Line Tools / Swift 5.9+
- Homebrew QEMU with D-Bus display support (`qemu-system-aarch64`, tested 11.1.4)
- Homebrew `dbus-daemon`
- Homebrew glib (`glib`, `gio`, `gobject`) and gettext — used by the display bridge
- edk2 aarch64 firmware (`edk2-aarch64-code.fd`, shipped with QEMU)

Install the runtime dependencies:

```sh
brew install qemu dbus glib gettext
```

## Build

```sh
cd mac
./build.sh                        # self-contained release .app -> mac/build/vDroid.app
./build.sh --dmg                  # also create drag-to-Applications build/vDroid-<ver>.dmg
./build.sh --debug --no-bundle-runtime  # fast dev build using Homebrew QEMU/dbus
./build.sh --sign "Developer ID Application: ..."
./scripts/notarize.sh --sign "Developer ID Application: ..." --profile "vdroid-notary"
```

`build.sh` compiles the Swift package, bundles `qemu-system-aarch64`, `qemu-img`,
`dbus-daemon`, `edk2-aarch64-code.fd`, `keymaps`, and a private `dbus-session.conf`,
recursively bundles all 29 non-system dylibs into `Contents/Frameworks` with `@rpath`
install names (verified 0 Homebrew runtime references), signs QEMU with
`com.apple.security.hypervisor`, and verifies the bundle with `codesign --verify --deep --strict`.

For development you can also use SwiftPM directly (falls back to Homebrew QEMU/dbus):

```sh
cd mac
swift build
swift run vDroid
```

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
