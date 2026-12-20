# 第三方组件与许可

本仓库包含或依赖以下第三方组件。它们分别遵循其原始许可，不因收录在本仓库而改变。

| 组件 | 版本 | 上游 | 许可 | 相关文件 |
|---|---|---|---|---|
| mac-ext4（ext4-core / ext4 CLI / Ext4.app FSKit 扩展） | 0.2.0 | https://github.com/watzon/mac-ext4/releases/tag/v0.2.0 | Apache License 2.0 | `Driver/LICENSE-mac-ext4.txt`, `Driver/Ext4.app`, `Driver/ext4`, `Driver/libext4fs.a` |
| macFUSE（FSKit 后端运行库与安装镜像） | 5.5.0 | https://github.com/macfuse/macfuse/releases/tag/macfuse-5.5.0 | 见许可原文（BSD 风格及附加条款） | `Driver/LICENSE-macfuse.rtf`, `Driver/macfuse-5.5.0.dmg` |
| TestVolume 测试镜像 | — | mac-ext4 0.2.0 发行包 | 随 mac-ext4 | `Driver/TestVolume.img.gz` |

说明：

- `Driver/Ext4.app` 与 `Driver/ext4` 保留 mac-ext4 开发者的原始签名（Team ID `MB5789APU7`）。
- `Driver/libext4fs.a` 由上游 ext4-core 编译而来，用于 `ext4-lvm-fuse` 的静态链接。
- macFUSE 5.5.0 安装镜像为官方发行包（SHA-256：`92c21ef2db4199bcf5bddc8e6efb57b23ecb9715f74ab38cba2c77ab226d3830`，见 `Driver/macfuse-5.5.0.sha256`）。
- 本仓库自有代码未声明开源许可（默认保留所有权利）。
