# M1520D 扫描开发记录

当前安装包通过 ICA 提供系统扫描入口。以下 eSCL 服务供旧版使用；日常操作见[使用指南](usage.md)。

扫描服务和 USB 采集工具以 ARM64 运行。扫描服务通过本机 Bonjour 注册
`Lenovo M1520D Native Scanner`，并仅在 `127.0.0.1:18632` 提供 eSCL 接口。
扫描服务把图像交给发起任务的 macOS 客户端，扫描期间在内存中保存图像。

## 构建

```sh
make deps
make scan
./Scan.command
```

打开「图像捕捉」，选择 `Lenovo M1520D Native Scanner`。可在详细选项中设定灰度或
彩色，以及 75、100、150、200、300、600 或 1200 dpi。临时运行时按 `Control-C` 停止。
可用 `./scripts/setup.sh scan-install` 安装当前用户的登录服务，
使用 `scan-status` 查询或 `scan-uninstall` 移除。

在 M4 Mac、macOS 27.3 上，ImageCaptureCore 已通过真实 USB 保存 A4 的 150 dpi 灰度、
300 dpi 灰度和 600 dpi 彩色 JPEG。另用同一台设备以 1200 × 600 dpi 采集了灰度测试页，
验证了 9920 × 7012 的原始像素与正常的灰阶数据。1200 档的彩色和黑白输出用模拟 USB 验证。

黑白文稿沿用灰度 USB 采集。直接请求 `BlackAndWhite1` 和 `image/png` 的 eSCL 客户端会收到 1 位 PNG，默认阈值为 128。多页扫描窗口可在 0–255 范围内选择黑白阈值，eSCL 客户端也可随任务提交阈值。模拟采集已经通过 ImageCaptureCore 验证黑白 PNG、彩色 JPEG 和单页 PDF 的保存。测试中 macOS 为黑白文稿请求灰度 JPEG，并将文件输出为只有黑白像素的 PNG。

## 多页扫描

`make deps` 和 `make settings` 会把 ARM64 采集程序装入 `build/M1520D-Settings.app`。打开工具栏中的「扫描」即可通过 USB 逐页采集。扫描图像放在当前会话的私有临时目录。应用根据左侧列表顺序按采集像素导出 PDF。逐页裁剪保存的是保留区域的实际纸面比例。退出时清理临时图像。

模拟 USB 验证了 150 dpi 黑白文稿、300 dpi 灰度、600 dpi 彩色、页序调整、删除和混合分辨率导出。实机逐页采集了 150 和 300 dpi 灰度文稿，调换页序后导出为两页 PDF，并核对了每页保留的采集像素尺寸。

## 按需驱动安装包

`make settings-native` 在 `build/native/M1520D.app` 中封装 CUPS 打印滤镜和 ARM64 ICA 扫描模块。用 `./scripts/build-native-installer.sh M1520D.pkg` 构建安装包。包通过同一份收据登记 App 和指向其内部模块的系统扫描链接。滤镜、扫描模块及它使用的 USB 采集程序都随 App 移除。

CUPS 滤镜已用系统栅格渲染、双面及两份打印数据验证。iPhone 通过系统的 Bonjour 注册发现了测试队列，并向 CUPS 提交作业正常出纸。发布期间打印代理处于退出状态。

测试包以 USB 序列号关联打印队列和扫描入口。原厂扫描模块还在时，macOS 已通过新模块打开和关闭扫描会话，读到 75 至 1200 dpi。用不访问 USB 的模拟采集程序替换采集端后，macOS 的 ImageCaptureCore 已收到并保存 300 dpi 灰度和 600 dpi 彩色 PNG。实际 USB 采集通过原有路径验证。

## USB 协议

M1520D（USB ID `17ef:56d0`）的扫描数据通过接口 0 的批量传输端点传送。
向 `0x02` 写命令，从 `0x82` 读状态和数据。打印使用另一 USB 接口。

| 报文 | 用途 |
| --- | --- |
| `53 6c 00 00 00 00 00 00` | 请求扫描会话 |
| `53 69 00 00 00 00 00 00` 加 160 字节 | 按原厂 Linux USB 格式提交平板扫描参数 |
| `64 00 00 00` 加 32 位小端长度 | 后续图像数据块的长度 |
| `73` 开头的 8 字节 | 命令或扫描状态。第二字节 `00` 为成功，`02` 为扫描仪忙，`03` 为预热，`09` 为设备已停止扫描 |
| `53 75 00 00 00 00 00 00` | 释放扫描会话 |

原厂 Linux 驱动在输出 75、100、150、200 dpi 时均请求设备以 300 dpi 采集。采集工具按输出像素覆盖的面积平均源像素，300 和 600 dpi 直接使用设备采集的像素。1200 档使用
原厂 1200 × 600 dpi 几何。eSCL 客户端请求 1200 × 1200 dpi 时，每行输出两次以维持正确的纸面比例。
多页扫描和显式请求 1200 × 600 dpi 的客户端可保存原始行。灰度每个像素
占一个字节，彩色使用交错排列的 8 位 RGB 通道。驱动裁掉扫描区外的额外行和列。全零
数据判为失败。

| 输出档位 | USB 采集分辨率 | USB 采集区（像素） | 裁除边缘后的 A4 输出像素 |
| --- | --- | --- | --- |
| 75 dpi | 300 dpi | 2496 × 3512 | 620 × 876 |
| 100 dpi | 300 dpi | 2496 × 3512 | 826 × 1168 |
| 150 dpi | 300 dpi | 2496 × 3512 | 1240 × 1753 |
| 200 dpi | 300 dpi | 2496 × 3512 | 1653 × 2337 |
| 300 dpi | 300 dpi | 2496 × 3507 | 2480 × 3506 |
| 600 dpi | 600 dpi | 4960 × 7015 | 4960 × 7012 |
| 1200 dpi | 1200 × 600 dpi | 9952 × 7017 | 9920 × 7012 |

对照使用联想发布的 Linux 驱动 1.0-43。用模拟 USB 运行了原厂的几何和报文生成程序，
再逐字节核对了各档的会话和设置报文（可变时间字段除外）。模拟数据验证了
分段 USB 读取、逐通道缩放，以及通过 ImageCaptureCore 为六种组合生成相应的 JPEG。
原厂 Linux 包可从
[联想领像驱动下载页](https://www.lenovoimage.com/index.php/services/servers_drivers?OS=Lin&ProCode=48002066&baseclass=0&cat_id=2&key_words=) 获取。

HTTP 监听器借鉴了 [brother-escl](https://github.com/grk/brother-escl)。许可证保存在
[`licenses/brother-escl-MIT.txt`](../licenses/brother-escl-MIT.txt)。

## 离线诊断

运行 `make deps` 后，`make test-scan-native` 可以验证 ICA 文件交付、取消和模拟 USB 重连，无需连接打印机。实际 USB 行为及已知限制见[验收记录](0.19.6-review.md)。
