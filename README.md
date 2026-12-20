# Ext4 读写台（Ext4 RW Console）

面向 Intel Mac 的 **ext2 / ext3 / ext4 与 Linux LVM2 原生挂载**图形工具。通过 Apple FSKit 把 ext4 分区、磁盘镜像或跨多个物理卷（PV）的 LVM2 逻辑卷挂入「访达」，无需虚拟机、内核扩展（kext）、关闭 SIP 或 `127.0.0.1` 回环。

![界面预览](界面预览.png)

## 功能

- **普通 ext4 分区 / 磁盘镜像**：通过 Disk Arbitration 与 `mac-ext4` 的 FSKit 扩展挂载，无需管理员密码；支持 `.img` / `.ext4` / `.raw` 镜像与外置盘。
- **Linux LVM2（多 PV）**：内嵌 `ext4-core` 静态引擎（mac-ext4 0.2.0 的 `libext4fs.a`）与 `ext4-lvm-fuse` 桥接程序，通过 **macFUSE 5 的 FSKit 后端**挂载；支持读写与只读。
- 读写挂载时由 ext4-core 自动重放未完成的 jbd2 日志，卸载时提交日志并标回 clean；只读挂载用内存 overlay，不写回设备。
- 只读/读写模式、安全卸载、容量进度条、占用进程提示、只读一致性检查（`ext4 check -n`）、菜单栏图标、深浅色界面。
- 3.2.1：修复 LVM 的 Unix socket 路径超长、块设备 flush（`DKIOCSYNCHRONIZE`）、FSKit 下新建文件/目录/符号链接（`setattr_x`）等实测问题，并加强 PV 身份复核与卸载结果校验。

## 下载与安装

从 [Releases](https://github.com/LL-fan/Ext4-RW-Console/releases/latest) 下载 `Ext4-RW-Console-3.2.1-macOS-x86_64.dmg`，双击打开后把 `Ext4 读写台.app` 拖入 `/Applications` 即可。

DMG 内含 Applications 链接、`使用说明.md` 与「首次打开必读.txt」。本应用为 ad-hoc 签名、未做 Apple 公证，首次打开若被 Gatekeeper 拦截，请到「系统设置 → 隐私与安全性」点「仍要打开」，或对 App 右键 → 打开。

首次挂载 LVM 需要 **macFUSE 5.5.0**：App 内已内嵌已校验的安装镜像，界面会给出安装入口；安装后在「系统设置 → 通用 → 登录项与扩展 → 按类别 → 文件系统扩展」中启用 **macFUSE** 与 **macFUSE (local)**（并保持 Ext4 File System 开启）。详细步骤见使用说明。

## 使用说明

完整操作与安全边界见 [使用说明.md](使用说明.md)。要点：

1. 启动时默认选中**只读**，不会自动挂载任何分区。
2. 读写挂载前请确认 Linux 已完全关机并备份数据，**不要**让虚拟机或其他系统同时访问同一个卷。
3. 用完后点「安全卸载」，等顶部显示未挂载再退出应用或关机。

## 从源码构建

要求 macOS 15.6+、Xcode Command Line Tools（`swiftc`、`clang`、`codesign`、`iconutil`）。

```sh
cd Source
./build.sh
```

构建产物在仓库根目录的 `Ext4 读写台.app`。`Driver/` 内是构建所需的第三方产物（原始签名的 `Ext4.app`、`ext4` 命令行工具、`libext4fs.a`、`TestVolume.img.gz` 与 macFUSE 5.5.0 安装镜像）。

## 验证

3.2.1 在本机（Intel Mac，macOS 26.7.4）完成：

- 128 MiB 测试镜像切成 6 个合成 PV：`ext4-lvm-fuse --selftest-rw` 8 项全过；重组镜像后 `ext4 check -n` 通过。
- 虚拟机内用 6 个 loop 设备建立真实 LVM2 元数据卷组并回传 PV 文件：`Ext4Console --lvm-probe` 解析成功。
- 安装 macFUSE 5.5.0 并启用 FSKit 模块后，用合成 6-PV 做真实 FSKit 挂载：读中文、4 MiB 写 + fsync + 改名、覆盖 rename、mkdir/rmdir、symlink、xattr、0444 写拒绝（EACCES）、`umount` 退出码 0、`ext4 check -n` 通过。

**尚未验证**：真实 6 个 PV 上的整机读写（测试时它们被另一台 QEMU 虚拟机占用，未触碰）。使用前请备份。

## 已知限制

- LVM 只支持线性段（`type = "striped"`, `stripe_count = 1`）；RAID、thin、snapshot 等不支持。
- 每个卷组目前自动取**最大的**可用线性 ext4 逻辑卷，暂不支持多 LV 选择。
- 挂载时要求该卷组的所有 PV 都未挂载；不能与 Linux 或虚拟机同时访问同一逻辑卷。
- 仅面向 Intel x86_64、macOS 15.6+ / Tahoe 26。
- 本项目属于实验性工具：写入前请做好备份。

## 目录

| 路径 | 内容 |
|---|---|
| `Source/` | Swift / C 源码、Info.plist、`build.sh` |
| `Driver/` | 构建与运行所需的第三方驱动/工具有关文件、许可文本 |
| `使用说明.md` | 面向使用者的完整说明 |
| `界面预览.png` / `深色预览.png` | 界面截图 |

## 许可与署名

- 本仓库自有代码未声明开源许可。
- ext4 驱动来自 [mac-ext4 0.2.0](https://github.com/watzon/mac-ext4/releases/tag/v0.2.0)（Apache 2.0，见 `Driver/LICENSE-mac-ext4.txt`）。
- LVM 挂载使用 [macFUSE 5.5.0](https://github.com/macfuse/macfuse/releases/tag/macfuse-5.5.0) 的 FSKit 后端（许可文本见 `Driver/LICENSE-macfuse.rtf`）。

详见 [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)。
