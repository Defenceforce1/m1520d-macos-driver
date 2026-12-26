# M1520D 开发指南

日常使用请看[安装说明](../README.md)和[使用指南](usage.md)。当前发布版为 [1.0.3](1.0.3-checks.md)。开发从 `main` 开始，复现某次发布请检出对应的版本标签。

## 从哪里开始

| 任务 | 入口 |
| --- | --- |
| 准备工具、构建 App、生成安装包 | [源码构建](build.md) |
| 查找单项测试、全量回归、真机验收 | [测试指南](../tests/README.md) |
| 查阅 USB 报文、扫描选区与分辨率 | [扫描开发记录](scanning.md) |
| 区分模拟结果、真机结果与已知限制 | [1.0.3 验收记录](1.0.3-checks.md) · [1.0.2 验收记录](1.0.2-checks.md) · [1.0.1 验收记录](1.0.1-checks.md) |
| 追溯旧版设计、安装迁移和处理过的问题 | [历史归档](history.md) |

## 代码结构

| 功能 | 主要文件 |
| --- | --- |
| 隔空打印 | [main.c](../src/main.c) 接收 IPP 作业，[airprint-policy.c](../src/airprint-policy.c) 实施接收限制。[raster.c](../src/raster.c)、[tone.c](../src/tone.c) 和 [lhpl.c](../src/lhpl.c) 处理光栅、灰阶与打印机数据流。 |
| USB 与设备信息 | [usb.c](../src/usb.c) 传输打印数据，[usb-status.c](../src/usb-status.c) 和 [printer-status.c](../src/printer-status.c) 读取并解析状态。[maintenance.c](../src/maintenance.c) 处理维护操作。 |
| 系统扫描 | [Scanner.m](../src/scan/ica/Scanner.m) 对接 macOS 图像捕捉，通过 [CaptureBridge.swift](../src/scan/ica/CaptureBridge.swift) 调用 [ScanRaster.swift](../src/scan/ScanRaster.swift) 和 [capture.c](../src/scan/capture.c)。 |
| 设置 App | [src/settings](../src/settings/) 包含打印设置、本次打印、多页文稿和复印。扫描与复印共用 USB 采集程序，复印排版由 [CopyJob.swift](../src/settings/CopyJob.swift) 处理。 |
| 依赖与打包 | [Makefile](../Makefile) 定义构建与测试目标。[build-deps.sh](../scripts/build-deps.sh) 固定上游版本及补丁顺序，[assemble.py](../scripts/assemble.py) 区分正式与验收配置，[build-native-installer.sh](../scripts/build-native-installer.sh) 生成安装包。 |

## 分支与发布

- 日常开发使用 `main`。需要隔离验证时，从当前主分支创建短期分支，合并后核对独有提交、开放的拉取请求、工作树和仓库内的分支引用。
- 用版本标签定位源码，用 [GitHub Releases](https://github.com/Defenceforce1/m1520d-macos-driver/releases) 分发安装包和校验文件。历史排查记录引用固定提交，避免长期依赖临时分支名。
- 单纯的文档整理只核对内容和链接。改动程序时按[测试指南](../tests/README.md)选择回归范围，把本次实测与历史结果分开记录。正式发布前更新安装说明、版本信息和发布附件的 SHA-256。
- 不提交构建目录、依赖缓存、安装包、个人扫描件、设备序列号或本机日志。
