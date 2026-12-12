# vDroid

[English](README.md) | [简体中文](README.zh-CN.md)

vDroid 是一个纯 Swift 原生 macOS 应用（~3 MB，**零外部依赖**），基于 **Apple `Virtualization.framework`**（`VZVirtualMachine`）在单窗口内直接运行现有的 UTM/QEMU Android 16 镜像（如 EvolutionX 16 `virtio_arm64`）。

**无需 QEMU、无需 `dbus-daemon`、无需 Homebrew、无需 VNC**：

- **纯 Swift `Qcow2Converter`**：导入 `UTM-VM-*.zip` 时自动将 `.qcow2` 转为 APFS 稀疏 `.raw` 镜像并自动修补无头显示参数
- **原生 `VZVirtualMachineView`**：硬件加速显示、鼠标/触控板/键盘输入、暂停/恢复与 PNG 截图
- **内置 ADB 本地转发**：自动从 `vmnet` 租约发现 VM IP，并用 `Network.framework` 转发 `127.0.0.1:<adbPort>` → `<vmIP>:5555`
- **APFS 瞬时快照**：`clonefile()` 零拷贝磁盘快照 + macOS 14 `saveMachineStateTo`/`restoreMachineStateFrom` 实时内存快照
- **原生 VirtIO 外设**：`virtio-gpu`（1–4 屏）、`virtio-sound`（CoreAudio）、`virtiofs` 共享目录、`virtio-console` 串口日志与内存气球回收

> 状态：**v0.2.0 — 纯 Swift Apple `Virtualization.framework`**。零第三方库，`vDroid.app` 仅 3.0 MB（`vDroid-0.2.0.dmg` 仅 2.1 MB）。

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
- 源码构建仅需 Xcode Command Line Tools / Swift 5.9+（**不需要安装任何 Homebrew 依赖**）

## 构建

```sh
cd mac
./build.sh                        # release .app -> mac/build/vDroid.app (~3 MB)
./build.sh --dmg                  # 同时生成拖拽安装镜像 build/vDroid-0.2.0.dmg (~2.1 MB)
./build.sh --debug                # debug 构建
./build.sh --sign "Developer ID Application: ..."
./scripts/notarize.sh --sign "Developer ID Application: ..." --profile "vdroid-notary"
```

`build.sh` 会编译纯 Swift Package、写入 `AppIcon.icns`、签入 `com.apple.security.virtualization`
权限（真实 Developer ID 自动开启 Hardened Runtime）并通过 `codesign --verify --deep --strict`。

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
