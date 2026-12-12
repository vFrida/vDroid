# Plan: vDroid — macOS 上的 Android 16 VM 运行器（C 方案）

## 1. 目标

开发一个原生 macOS 应用 **vDroid**，直接运行现有的 UTM/QEMU 镜像：

- `EX16/UTM-VM-lineage-EvolutionX-16.0-20261211-virtio_arm64-11.0-Vanilla-Unofficial.zip`
- 解压后的 `.utm` bundle（`config.plist` + `Data/*.qcow2` + `efi_vars.fd`）

要求：

- 单窗口内嵌显示，不依赖 QEMU cocoa 独立窗口
- 通过 QEMU 官方 API 控制（QMP + D-Bus display），不解析 CLI 输出
- Apple Silicon + HVF 加速
- 可导入、启动、停止、重置、截图、串口控制台、快照
- 后续可扩展音频、剪贴板、共享目录

## 2. 技术决策

### 选择 C：QEMU + 自定义显示前端

实现方式：**QEMU 官方 `-display dbus` + App 侧实现 `org.qemu.Display1.Listener`**

理由：

- QEMU 无稳定嵌入式库 API，D-Bus display 是官方支持的 out-of-process UI 接口
- 不改 QEMU 源码，避免维护 fork
- 提供共享内存 Scanout（ScanoutMap/UpdateMap），延迟低于 VNC
- 同时暴露键盘/鼠标/多点触控/音频/剪贴板/串口接口
- QMP 负责生命周期与输入，D-Bus 负责显示与多媒体

### 不选

- D（Virtualization.framework）：设备模型不匹配（无 virtio-gpu-gl、无 AC97、NAT 无 hostfwd），需重做镜像
- VNC 内嵌：延迟和 CPU 开销高于共享内存
- libvirt：macOS/HVF 不支持
- 修改 QEMU 增加编译期 backend：维护成本高，D-Bus 已覆盖需求

## 3. 环境验证结果

- QEMU 11.1.4（Homebrew），支持 `-display dbus`、`-audiodev dbus`
- 支持 `virtio-gpu-pci`，**不支持 `virtio-gpu-gl-pci`**（无 virgl）
- 镜像带 SwiftShader，现有启动使用 `virtio-gpu-pci`，2D 路线可行
- `ScanoutMap` / `UpdateMap` 接口存在，macOS 通过 memfd 临时文件 + FD 传递
- `dbus-daemon` 已安装（Homebrew 1.16.6），glib/GDBus 可用
- QEMU 依赖 40 个 dylib，edk2 64MB，发布需打包

### Phase 0 Spike 结果（2026-12-12，已完成）

- 私有 `dbus-daemon` + `qemu -display dbus,addr=unix:path=...` 启动成功
- `RegisterListener` 通过 socketpair FD 注册成功；QEMU 侧是 auth server，App 侧用 `G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT` 建 peer 连接
- 收到 `ScanoutMap`：`720x1280`、`stride=3072`、`pixman_format=0x20020888`（x8r8g8b8），mmap 3.8MB
- 首帧已渲染为 Android 锁屏界面，证明共享内存显示链路可用
- QEMU 11.1.4 的 `virtio-gpu-pci` 2D 路线满足当前 SwiftShader 镜像

### Phase 1 进展（2026-12-12）

- `macos-app/` Swift Package 可 `swift build` / 运行
- 已实现：私有 dbus 启动、QEMU 启动、QMP 连接、D-Bus 显示桥、SwiftUI 单窗口、日志与状态
- 已实现：键盘/鼠标/滚轮输入映射（`Input/KeycodeMap.swift`、`Input/InputController.swift`），事件走私有串行队列 + 鼠标移动合并，QMP 加锁线程安全；显示视图支持首响应者与跟踪区
- 已实现：`.utm` 选择/EX16 自动发现 + UserDefaults 记忆
- 已实现：Metal 渲染（`Display/MetalRenderer.swift`，MTKView + 运行时 MSL + 共享纹理），只上传脏矩形、按帧通知重绘；Retina 自动、等比缩放、黑边填充
- 已实现：PNG 截图（工具栏 Screenshot…）
- 已实现：`build.sh` 组装 .app、打包 Homebrew dylib 为 @rpath、ad-hoc 签名并通过 `codesign --verify`
- 已用 `/tmp/VirtDroid-Test.utm` 验证：`sys.boot_completed=1`，锁屏经 Metal 正常显示；空闲时 app ~0% CPU、QEMU ~4%
- 待办：正式签名/公证

### Phase 2 进展（2026-12-12）

- 脏矩形更新、Metal 渲染、Retina、截图已完成
- 串口控制台已完成：QEMU `socket` chardev + `serial.log`，Unix socket 双向读写、ANSI 清理、10Hz 限流；右侧分栏 Serial Console / App Log，支持发送命令
- 控制台输出用 NSTextView 增量追加，启动日志刷屏时 app CPU 从 ~99% 降至 ~2%
- 全屏/缩放已完成：Fit to Window / Actual Size（⌘9 / ⌘0）、⌘= / ⌘- 缩放、触控板捏合、工具栏 View 菜单与 Display 主菜单；输入坐标随缩放同步
- 注意：当前镜像未启动 console 服务（无 `init.svc.console`），串口仅能看内核日志；发送功能需 guest 配置 console shell
- Phase 2 全部完成

### Phase 3 进展（2026-12-12）

- 快照管理已完成（`VM/SnapshotManager.swift`、`UI/SnapshotsView.swift`、`VM/QmpClient.swift`）：
  - 运行态通过 QMP 异步 job API（`snapshot-save` / `snapshot-load` / `snapshot-delete`、`query-jobs`、`job-dismiss`、`query-named-block-nodes`）保存/恢复/删除含内存状态的 Live 快照
  - 启动 QEMU 时为 `vda` / `vdb` 及 qcow2 格式的 `efi_vars.fd`（自动检测 `QFI\xfb` 魔数）分配 `node-name`，覆盖完整磁盘与 UEFI 变量
  - 停止态通过 `qemu-img info --output=json` 与 `qemu-img snapshot` 支持查看、创建、恢复（仅 Disk 快照）与删除离线磁盘快照，并带失败回滚
  - 右侧分栏新增 `Snapshots` 标签页，支持列表、Live/Disk 标识、恢复/删除确认弹窗、快照执行期间锁定生命周期按钮
  - 已验证：QEMU 11.1.4 完整设备组 QMP `snapshot-save` / `snapshot-load` / `snapshot-delete` 通过；`SnapshotManager` 离线生命周期测试与 `swift build -c release` 通过
- `UTM-VM-*.zip` 导入与本地环境管理已完成（`VM/VMImporter.swift`、`VM/VMManager.swift`、`UI/ContentView.swift`）：
  - 移除对 `VIRTDROID_IMAGE` 环境变量的依赖，直接双击/启动 `vDroid.app` 即可选择或拖拽 `UTM-VM-*.zip` 自动解压校验并创建到 `~/Library/Application Support/vDroid/VMs/`
  - 兼容标准 `.utm` 打包结构与扁平 `Data/` 结构，自动忽略 `__MACOSX`、重名自动递增后缀、失败清理临时目录，并读取 `config.plist` 内存/CPU 配置
  - 工具栏提供已创建 Android 环境切换菜单、一键 `Import .zip…` 与 `Reveal VMs Folder`，空态/就绪态画布提供引导按钮与拖拽导入
  - 运行态 Unix socket 目录改用基于路径哈希的短 ID（`vd-<12hex>`），避免长名称 zip 超出 macOS `sockaddr_un.sun_path` 104 字节上限
  - 自动修复无头镜像显示参数（`VMImporter.applyDisplayConfigIfNeeded`）：导入 zip 与启动前自动检测 `vda.qcow2` 中 `vendor_boot`（`VNDRBOOT`）命令行，若含 `androidboot.gpu=vkms` / `virtio_gpu.modeset=0` 则在满足 `QCOW_OFLAG_COPIED` 且未压缩的安全条件下原地移除并写入配置的 `virtio_gpu.force_resolution` 与 `androidboot.lcd_density`，确保开箱即出图
- VM 虚拟配置面板已完成（`UI/VMConfigSheet.swift`、`VM/VMImporter.swift`）：
  - 导入 `UTM-VM-*.zip` 创建环境时自动弹出 **Create Android VM** 配置面板，已有环境在停止态也可通过工具栏/画布 **Settings** 随时修改
  - 支持配置：名称、CPU 核数、内存（RAM）、分辨率与 DPI（含手机/平板/桌面预设与自定义）、ADB/Fastboot 转发端口、音频开关
  - 配置持久化保存在对应 `.utm/vdroid.json`（兼容读取旧 `virtdroid.json`），修改分辨率/DPI 时同步更新 `vendor_boot` 命令行
- 鼠标与触控板输入优化已完成（`VM/VMManager.swift`、`VM/QmpClient.swift`、`Input/InputController.swift`、`Display/MetalRenderer.swift`）：
  - 移除冗余的 `usb-mouse` 设备，避免 QEMU 将 `btn`/`wheel` 路由给 `usb-mouse` 导致 Android `tablet2multitouch` 收不到点击事件
  - 坐标与按键事件合并为单次原子 `input-send-event`，并支持拖拽边缘钳制（下拉通知栏/底部上滑手势不断触）
  - MacBook 触控板双指上下/左右滑动转为原生触摸拖拽（保留 Android 原生惯性滚动与左右切屏）
- D-Bus 音频与音量控制已完成（`CDBusDisplay.c`、`VM/AudioBridge.swift`、`UI/ContentView.swift`）：
  - QEMU 使用 `-audiodev dbus,id=audio0` 与 `-display dbus,...,audiodev=audio0`，App 侧实现 `org.qemu.Display1.AudioOutListener`（`Init` / `Fini` / `SetEnabled` / `SetVolume` / `Write`）
  - 通过 `AVAudioEngine` + `AVAudioSourceNode` 与 `os_unfair_lock` 固定容量 Float32 环形缓冲区（~250ms 延迟上限）低延迟播放，空闲自动暂停
  - 工具栏新增扬声器弹出面板，支持应用内静音切换与 0–100% 音量滑块（持久化记忆）
  - 已验证：实机运行 `VM1` 出现 `audio listener registered`，与 D-Bus 显示链路协同正常
- 共享目录（virtio-9p）已完成（`VM/VMImporter.swift`、`VM/VMManager.swift`、`UI/VMConfigSheet.swift`）：
  - `VMSettings` 新增 `sharedFolderPath` / `sharedFolderReadOnly`（向后兼容旧 `vdroid.json` / `virtdroid.json`），配置面板支持选择宿主机目录、只读开关与挂载命令提示
  - 启动 QEMU 自动挂载 `-fsdev local,security_model=mapped-xattr` + `-device virtio-9p-pci,mount_tag=hostshare`（Android guest 内核已确认包含 `9p` 文件系统支持）
- 剪贴板已完成（`CDBusDisplay.c`、`VM/ClipboardBridge.swift`、`Input/InputController.swift`）：
  - QEMU 挂载 `virtio-serial-pci` + `qemu-vdagent`（`clipboard=on`），App 侧实现对称 `org.qemu.Display1.Clipboard`（`Register` / `Unregister` / `Grab` / `Release` / `Request`）并与 `NSPasteboard.general` 双向同步（支持含 `spice-vdagent` 的 guest）
  - 新增工具栏 Paste 按钮与菜单快捷键 `⌘⇧V`，支持直接将 macOS 剪贴板文本通过 QMP 键入当前聚焦的 Android 输入框（无需 guest 安装 `spice-vdagent` 或 ADB）
  - 已验证：实机运行 `VM1` 同时成功注册 `display 1`、`audio`、`clipboard` 三个 D-Bus listener，且与快照兼容
- 多显示器已完成（`CDBusDisplay.c`、`Display/DisplayBridge.swift`、`VM/VMManager.swift`、`UI/VMConfigSheet.swift`、`UI/ContentView.swift`）：
  - `VMSettings` 与配置面板新增 `Displays`（1–4 屏），多屏时通过 `-device virtio-gpu-pci,max_outputs=N` 导出 `Console_0`..`Console_{N-1}`，并为副屏调用 `org.qemu.Display1.Console.SetUIInfo` 激活 scanout
  - 工具栏支持 `Side by Side` 并排显示与单屏切换（`Display 1` / `Display 2` …），每屏独立 Metal 渲染
- Phase 3 全部完成

### Phase 4 进展（2026-12-12）

- 自包含应用打包已完成（`mac/build.sh`、`mac/scripts/qemu.entitlements`、`mac/scripts/dbus-session.conf`、`mac/scripts/notarize.sh`）：
  - `build.sh` 默认将 `qemu-system-aarch64`、`qemu-img`、`dbus-daemon` 打入 `Contents/Helpers/`，将 `edk2-aarch64-code.fd`、`efi-virtio.rom`、`keymaps/`、`dbus-session.conf` 打入 `Contents/Resources/`
  - BFS 递归打包全部 29 个非系统 dylib 到 `Contents/Frameworks/` 并重写为 `@rpath`，自动校验 **0 条** `/opt/homebrew` 或 `/usr/local` 外部依赖残留
  - 为内置 `qemu-system-aarch64` 签入 `com.apple.security.hypervisor` 与 `com.apple.security.cs.allow-jit` entitlement；使用真实 Developer ID 证书时自动启用 Hardened Runtime（`--options runtime --timestamp`），通过 `codesign --verify --deep --strict`
  - `VMManager` 与 `SnapshotManager` 优先解析 `.app` 内置运行时与 `-L` 固件目录，开发模式（`swift run`）自动回退 Homebrew
  - `--dmg` 生成含 `/Applications` 快捷方式的拖拽安装镜像（`vDroid-0.1.0.dmg`，19MB；`vDroid.app` 126MB），并提供 `scripts/notarize.sh` 支持 Apple `notarytool` 公证与 `stapler` 装订
  - 已实机验证：自包含 `vDroid.app` 直接调用内置 `dbus-daemon`、`qemu-system-aarch64`（HVF）与 `edk2`，`display 1`、`audio`、`clipboard` 全部正常注册
- 待办：接入正式 Apple Developer ID 证书公证与自动更新（Sparkle）

### Phase 5 架构升级：迁移至 Apple `Virtualization.framework`（v0.2.0，2026-12-13）

经 Spike 实测确认 EvolutionX 16 内核原生编入 `virtio_gpu`、`virtio_snd`、`virtiofs`、`virtio_balloon`、`virtio_console`、`vmw_vsock`，且 Apple `VZEFIBootLoader` 可直接引导启动到 `sys.boot_completed=1`，现已完成全栈迁移，**彻底脱离 QEMU、`dbus-daemon`、GLib 与任何 Homebrew 依赖**：

- **纯 Swift 零外部依赖**：移除 `CDBusDisplay`（C/GDBus）、`QmpClient`、`AudioBridge`、`ClipboardBridge`、`MetalRenderer`、`InputController` 等，仅链接 Apple 系统框架；`vDroid.app` 从 **128 MB** 降至 **3.0 MB**，`vDroid-0.2.0.dmg` 仅 **2.1 MB**
- **纯 Swift qcow2 → APFS 稀疏 raw 转换器**（`VM/Qcow2Converter.swift`）：无需 `qemu-img`，支持 qcow2 v2/v3 未压缩/zlib 压缩/零簇稀疏转换，并自动修补 `vendor_boot`（移除无头 `vkms`/`modeset=0`、写入分辨率/DPI、追加 `console=hvc0`）
- **原生虚拟化与显示**（`VM/VMManager.swift`、`Display/VZDisplayView.swift`）：`VZVirtualMachine` + `VZVirtualMachineView` 原生渲染，支持 Start / Pause / Resume / Stop / Reset、1–4 屏扫描输出、`VZVirtioSoundDevice`（CoreAudio）、`VZVirtioFileSystemDevice`（`virtiofs`）、内存气球回收（`virtio_balloon`）
- **本地 ADB 转发**（`VM/AdbPortForwarder.swift`）：按稳定 MAC 自动从 `/var/db/dhcpd_leases` 发现 VM 的 `192.168.64.x` IP，并用 `Network.framework` 自动转发 `127.0.0.1:<adbPort> → <vmIP>:5555`
- **APFS 瞬时快照**（`VM/SnapshotManager.swift`）：采用 `clonefile()` 零拷贝克隆磁盘 + macOS 14 `saveMachineStateTo` / `restoreMachineStateFrom` 支持离线与实时内存快照（停止态也可直接恢复 Live 快照）
- **单窗口与签名**：`Window("vDroid", id: "main")` 防重复窗口，`scripts/vdroid.entitlements` 仅需 `com.apple.security.virtualization`

镜像配置要点：

- Backend=QEMU，UEFI，2 vCPU / 2048MB
- vda/vdb qcow2，virtio-blk
- virtio-gpu-gl-pci（实际用 virtio-gpu-pci）
- AC97 声卡
- 网络 Emulated，hostfwd 5555/5554
- USB 3.0 HID

## 4. 总体架构

```
vDroid.app (SwiftUI)
├─ VMLibraryView / VMConfigView / VMWindowView
├─ VMManager
│   ├─ 私有 dbus-daemon（每个 VM 一个 session bus）
│   ├─ QEMU Process（参数数组，不经过 shell）
│   ├─ QmpClient（Unix socket + JSON）
│   └─ DBusDisplayClient（GDBus + ObjC++ 桥）
├─ VMDisplayView（NSView + Metal）
│   ├─ ScanoutMap → mmap → MTLTexture
│   ├─ UpdateMap → 脏矩形重绘
│   └─ Retina / 缩放 / 光标
├─ InputController（NSEvent → QMP input-send-event）
├─ SerialConsole（hvc0 socket）
├─ SnapshotManager（QMP savevm/loadvm）
└─ LogView / StatusView
```

## 5. 目录结构

```
macos-app/
├─ vDroid.xcodeproj
├─ vDroid/
│   ├─ App/
│   │   ├─ vDroidApp.swift
│   │   └─ AppState.swift
│   ├─ VM/
│   │   ├─ VMManager.swift
│   │   ├─ QmpClient.swift
│   │   ├─ QemuProcess.swift
│   │   ├─ VMState.swift
│   │   ├─ SerialConsole.swift
│   │   └─ SnapshotManager.swift
│   ├─ Display/
│   │   ├─ DBusDisplayClient.h/.mm
│   │   ├─ DisplayListener.mm
│   │   ├─ VMDisplayView.swift
│   │   ├─ MetalRenderer.swift
│   │   └─ CursorRenderer.swift
│   ├─ Input/
│   │   ├─ InputController.swift
│   │   └─ KeycodeMap.swift
│   ├─ UI/
│   │   ├─ VMLibraryView.swift
│   │   ├─ VMWindowView.swift
│   │   ├─ SerialConsoleView.swift
│   │   └─ SettingsView.swift
│   └─ Resources/
│       ├─ qemu-system-aarch64
│       ├─ edk2-aarch64-code.fd
│       ├─ keymaps/
│       └─ dbus-daemon
└─ scripts/
    ├─ bundle-dylibs.sh
    ├─ sign.sh
    └─ notarize.sh
```

## 6. 核心流程

### 6.1 启动

1. 解压/校验镜像（vda/vdb/efi_vars）
2. 创建状态目录：`~/Library/Application Support/vDroid/VMs/<uuid>/`
3. 启动私有 `dbus-daemon --session --address=unix:path=<bus.sock> --nofork`
4. 启动 QEMU：
   - `-display dbus,addr=unix:path=<bus.sock>,gl=off`
   - `-qmp unix:<qmp.sock>,server=on,wait=off`
   - 保留 pflash/virtio-blk/net/usb/serial
   - MVP 音频用 `-audiodev coreaudio`
5. QMP 连接，等待 `query-status` running
6. GDBus 连接 bus，等待 `/org/qemu/Display1/VM`
7. 枚举 Console，调用 `RegisterListener`
8. 显示窗口，开始渲染

### 6.2 显示

- App 在 Listener 的 `Interfaces` 中声明支持 `org.qemu.Display1.Listener.Unix.Map`
- QEMU 优先调用 `ScanoutMap(fd, offset, width, height, stride, pixman_format)`
- App `mmap`，按 `X8R8G8B8`/`A8R8G8B8` 转 `BGRA8Unorm`
- `UpdateMap(x,y,w,h)` 只更新脏矩形
- `CVDisplayLink` 驱动，主线程合并重绘
- 光标：`CursorDefine`/`MouseSet` 软件绘制，或隐藏由 guest 绘制
- 动态分辨率：`Console.SetUIInfo` / `UIInfo.Apply`

### 6.3 输入

统一走 QMP `input-send-event`：

- 键盘：macOS keycode → QEMU qcode
- 鼠标：`abs`（usb-tablet）或 `rel`
- 触摸：`mtt`（begin/update/end）
- 滚轮：`btn` wheel-up/down
- 组合键捕获/释放（Cmd/Ctrl 切换）

### 6.4 生命周期

- start / stop（QMP quit）/ reset（system_reset）/ powerdown
- 关闭窗口策略：停止 or 后台保留
- 崩溃清理：QEMU、dbus-daemon、socket
- 日志：QEMU stdout/stderr、serial.log、dbus.log

### 6.5 扩展

- 音频：`Audio.RegisterOutListener` → AVAudioEngine
- 剪贴板：`Clipboard.Register/Grab/Request` ↔ NSPasteboard
- 快照：QMP `savevm`/`loadvm` 或 qcow2 snapshot
- 共享目录：virtio-9p（macOS 比 virtiofs 稳）

## 7. 里程碑

| 阶段 | 内容 | 验收 | 预估 |
|---|---|---|---|
| 0 Spike | 私有 dbus + `-display dbus` + gdbus 枚举 + C/GDBus listener 验证 ScanoutMap、FD、帧率 | ✅ 已拿到 720x1280 首帧并渲染锁屏 | 完成 |
| 1 MVP | Swift App 骨架、QMP、启动/停止/状态、D-Bus 显示、键盘鼠标、Metal 渲染 | 单窗口可显示 Android 并流畅操作 | 完成 |
| 2 体验 | 全屏、缩放、串口、日志分栏 | 流畅度达标、可调试 | 完成 |
| 3 完善 | 音频、剪贴板、快照、共享目录、多显示器 | 功能完整 | 完成 |
| 4 发布 | 正式签名、公证、DMG、自动更新 | 可分发安装 | 进行中（已升级纯 Swift Virtualization.framework 3MB 包体/DMG/公证脚本，待接正式证书公证） |

## 8. 风险与应对

| 风险 | 应对 |
|---|---|
| macOS ScanoutMap FD/格式不兼容 | Spike 先验证；退化到 `Scanout` 字节数组 |
| Homebrew QEMU 无 virgl | 使用 SwiftShader 镜像；必要时自编 QEMU + virglrenderer |
| dbus-daemon 分发 | 内置 + 私有配置；遵守 AFL/GPL |
| 输入映射不跟手 | qcode 表逐键验证；触摸用 mtt |
| QEMU 子进程签名/沙盒 | 先非沙盒 Developer ID；统一签名所有 Mach-O |
| QEMU 升级接口变动 | 锁定 11.1.4；运行时能力探测 |
| 性能/功耗 | Metal 上传 + 脏矩形；限制帧率；监控 CPU |

## 9. 验收标准

- 导入 zip 后一键启动，10 秒内出现 QEMU 画面
- `sys.boot_completed=1`，桌面可操作
- 键盘、鼠标、触摸、滚轮正常
- 关闭/重启/重置/截图/串口可用
- 连续运行 30 分钟无崩溃、无明显内存增长
- 签名公证后的 DMG 在干净 Mac 上可安装运行

## 10. 应用标识

- 应用名：**vDroid**
- 工程：`vDroid.xcodeproj`
- Bundle ID：`com.vdroid.vDroid`（如有团队域名再替换）
- 状态目录：`~/Library/Application Support/vDroid/`

## 11. 待确认

1. 最低 macOS 版本 / 是否仅 Apple Silicon？
2. 首发是否必须含音频、剪贴板、快照？
3. 分发方式：官网 DMG / 内部 / App Store？

## 12. 架构演进（v0.2.0：Apple Virtualization.framework）

- 已全面脱离 QEMU / `dbus-daemon` / GLib / Homebrew 依赖，迁移为纯 Swift + `Virtualization.framework`（包体由 128 MB 降至 3.0 MB，DMG 2.2 MB）。
- 内置纯 Swift `qcow2` → APFS 稀疏 `.raw` 转换器、`vendor_boot` 显示/串口参数修补、以及 `super` 分区原位等长修补（将 `vendor.tablet2multitouch.device_names`、`ro.minui.blacklist_input_devices` 与 `excluded-input-devices.xml` 从 QEMU Tablet 切换为 `Apple Inc. Virtual USB Digitizer`，并缓存偏移实现后续启动毫秒级校验）。
- `VZDisplayView` 修复了键盘自动获取 First Responder、`capturesSystemKeys = false` 保留 macOS 快捷键、触控板双指滑动/鼠标滚轮转换为 Android 原生触摸拖拽（含边缘自动续滑与惯性 fling），并移除 `.scaleEffect` 避免缩放时鼠标点击坐标偏移。
