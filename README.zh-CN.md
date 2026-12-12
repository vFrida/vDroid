# vDroid

[English](README.md) | [简体中文](README.zh-CN.md)

vDroid 是一个原生 macOS 应用，在单窗口内直接运行现有的 UTM/QEMU Android
镜像（例如 Android 16 / EvolutionX 16 的 virtio 镜像），不需要独立的 QEMU
窗口，也不需要 VNC 客户端。

只通过 QEMU 官方接口驱动：

- **QMP**（Unix socket 上的 JSON）负责生命周期与输入
- **QEMU D-Bus display**（`org.qemu.Display1`）负责共享内存显示

> 状态：**Phase 1 MVP**。内嵌显示、启动/停止/重置、镜像选择、键盘/鼠标/滚轮
> 输入已可用；Metal 渲染、快照、音频 UI、剪贴板、分发打包仍在进行中。

## 功能

- 单窗口内嵌显示（无 QEMU cocoa 窗口，无 VNC）
- 通过 `ScanoutMap` / `UpdateMap` 共享内存显示（对 D-Bus 传递的 memfd 做 mmap），最高 30 fps
- 每个 VM 一个私有 `dbus-daemon` session bus
- 通过 QMP 管理生命周期：启动、停止、重置、查询状态
- 键盘 / 鼠标 / 滚轮映射为 QMP `input-send-event`（绝对指针走 `usb-tablet`）
- `.utm` 镜像选择器，选择可持久化，并支持自动发现
- 实时日志面板与落盘日志

## 工作原理

```
vDroid.app (SwiftUI)
├─ VMManager               生命周期、QEMU/dbus 进程、日志
├─ QmpClient               Unix socket + JSON，加锁串行化
├─ DisplayBridge           D-Bus 帧 -> CGImage（限流 30 fps）
├─ VMDisplayView           NSView 渲染 + 输入捕获
├─ InputController         AppKit 事件 -> QMP 输入事件
│    └─ KeycodeMap         macOS 键码 -> QEMU qcode
└─ CDBusDisplay (C/GDBus)  org.qemu.Display1.Listener + Listener.Unix.Map
```

启动流程：

1. 创建私有 session bus：`dbus-daemon --session --address=unix:path=<bus.sock>`
2. 启动 QEMU，带 `-display dbus,addr=unix:path=<bus.sock>,gl=off` 与
   `-qmp unix:<qmp.sock>,server=on,wait=off`
3. 连接 QMP，等待 `running`
4. 通过 bus 注册显示监听；QEMU 回调 `ScanoutMap(fd, ...)`
5. `mmap` 扫描缓冲，将脏区域绘制到窗口

## 环境要求

- macOS 14 或更新，**Apple Silicon**
- Xcode Command Line Tools / Swift 5.9+
- 支持 D-Bus display 的 Homebrew QEMU（`qemu-system-aarch64`，实测 11.1.4）
- Homebrew `dbus-daemon`
- Homebrew glib（`glib`、`gio`、`gobject`）与 gettext —— 显示桥依赖
- edk2 aarch64 固件（`edk2-aarch64-code.fd`，随 QEMU 提供）

安装运行时依赖：

```sh
brew install qemu dbus glib gettext
```

## 构建

```sh
cd mac
./build.sh                        # 自包含 release .app -> mac/build/vDroid.app
./build.sh --dmg                  # 同时生成含 /Applications 快捷方式的 build/vDroid-<ver>.dmg
./build.sh --debug --no-bundle-runtime  # 本地快速开发构建（运行时用 Homebrew QEMU/dbus）
./build.sh --sign "Developer ID Application: ..."
./scripts/notarize.sh --sign "Developer ID Application: ..." --profile "vdroid-notary"
```

`build.sh` 会编译 Swift Package，将 `qemu-system-aarch64`、`qemu-img`、`dbus-daemon`、
`edk2-aarch64-code.fd`、`keymaps` 及私有 `dbus-session.conf` 打进 `.app`，把全部非系统
dylib 递归打包到 `Contents/Frameworks` 并改写为 `@rpath`（自动校验 0 条 Homebrew 外部依赖），
为内置 QEMU 签入 `com.apple.security.hypervisor` 权限并通过 `codesign --verify --deep --strict`。

开发时也可以直接用 SwiftPM（自动回退到 Homebrew QEMU/dbus）：

```sh
cd mac
swift build
swift run vDroid
```

## 运行

图形界面：

1. 直接启动 `vDroid.app`
2. 点击 **Import .zip…**（或拖入 `UTM-VM-*.zip` / `.utm` 到窗口），按需配置 CPU、内存、分辨率与端口创建 Android 环境
3. 点击 **Start**

命令行自动启动上次选中的 VM：

```sh
open ./mac/build/vDroid.app --args --autostart
```

已创建的环境保存在 `~/Library/Application Support/vDroid/VMs/`。

### 镜像格式

UTM 风格的 bundle：

```
VM.utm/
├─ config.plist        # 可选元数据
└─ Data/
   ├─ vda.qcow2        # 系统 / userdata
   ├─ vdb.qcow2        # 第二块磁盘
   └─ efi_vars.fd      # UEFI 变量
```

### 默认 VM 配置

- `-machine virt -accel hvf -cpu host`
- 2 GB 内存，4 vCPU（见 `VMManager.swift` 中的 `VMConfig`）
- virtio-blk（vda 启动、vdb 数据）、virtio-net（user NAT）、virtio-rng、virtio-gpu-pci
- Intel HDA 音频，USB 3.0 xHCI + tablet/keyboard/mouse
- ADB 转发到 `127.0.0.1:5556`，fastboot 转发到 `127.0.0.1:5557`
- 串口日志：`<tmp>/vDroid-<vm>/serial.log`

## 运行时文件

- 状态/日志：`~/Library/Application Support/vDroid/<vm>/`
  （`vdroid.log`、`qemu.log`、`dbus.log`）
- Socket 与串口：`$(getconf DARWIN_USER_TEMP_DIR)/vDroid-<vm>/`
  （`bus.sock`、`qmp.sock`、`serial.log`）

## 直接进入系统（跳过 GRUB 菜单）

部分 virtio Android 镜像开机前会显示 GRUB 菜单。要直接进入系统，可在 ESP 的
`/boot/grub/grub.cfg` 中把正常启动分支的 `timeout` 设为 `0`：

```
else
    # Normal boot
    set default=$grub_android_default
    set timeout=0
fi
```

挂载镜像的 EFI 分区、修改该段、重新打包，并保留原始磁盘镜像的备份。recovery /
bootonce 分支可保持不变。

## 当前限制

- 渲染是 CPU 侧 `CGImage` 绘制，尚未使用 Metal（Phase 2）
- 暂不支持触摸（`mtt`）、剪贴板、快照、共享目录、多显示器
- Homebrew QEMU 无 `virtio-gpu-gl`，镜像需使用软件渲染（SwiftShader）配合
  `virtio-gpu-pci`
- QEMU 的 QMP socket 为单客户端，vDroid 占用时外部工具无法接入
- 尚未实现 Qt/GTK D-Bus 音频与剪贴板监听

## 路线图

| 阶段 | 内容 | 状态 |
|---|---|---|
| 0 | 私有 dbus + D-Bus 显示验证 | 完成 |
| 1 | Swift App、QMP、生命周期、内嵌显示、输入 | 完成（MVP） |
| 2 | 脏矩形 + Metal、Retina、全屏、串口 UI、截图 | 进行中 |
| 3 | 音频、剪贴板、快照、共享目录 | 计划中 |
| 4 | dylib/QEMU 打包、签名、公证、DMG、更新 | 计划中 |

## 目录结构

```
Plan.md                     设计与里程碑
mac/
├─ Package.swift            Swift Package（可执行 + C target）
├─ build.sh                 构建 / 打包 / 签名 / DMG
├─ Sources/CDBusDisplay/    C/GDBus 显示监听
└─ Sources/vDroid/       SwiftUI 应用
   ├─ App/                  入口
   ├─ VM/                   VMManager、QmpClient
   ├─ Display/              DisplayBridge、VMDisplayView
   ├─ Input/                InputController、KeycodeMap
   └─ UI/                   ContentView
```
