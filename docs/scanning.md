# M1520D 扫描开发记录

扫描服务和 USB 采集工具以 ARM64 运行。扫描服务通过本机 Bonjour 注册
`Lenovo M1520D Native Scanner`，并仅在 `127.0.0.1:18632` 提供 eSCL 接口。
扫描服务把图像交给发起任务的 macOS 客户端，扫描期间在内存中保存图像。

## 构建

```sh
make deps
make scan
./Scan.command
```

打开「图像捕捉」，选择 `Lenovo M1520D Native Scanner`。macOS 27.3 的 ImageCaptureCore
已从 USB 连接的 M1520D 实机保存一张可读的 A4 灰度 JPEG，输出为 1240 × 1753 像素、150 dpi。
扫描功能由前台服务提供，按 `Control-C` 可停止。

## USB 协议

M1520D（USB ID `17ef:56d0`）的扫描数据通过接口 0 的批量传输端点传送。
向 `0x02` 写命令，从 `0x82` 读状态和数据。打印使用另一 USB 接口。

| 报文 | 用途 |
| --- | --- |
| `53 6c 00 00 00 00 00 00` | 请求扫描会话 |
| `53 69 00 00 00 00 00 00` 加 160 字节 | 按原厂 Linux USB 格式提交平板扫描参数 |
| `64 00 00 00` 加 32 位小端长度 | 后续图像数据块的长度 |
| `73` 开头的 8 字节 | 命令或扫描状态。第二字节 `00` 为成功，`02` 为未锁定，`03` 为预热，`09` 为设备已停止扫描 |
| `53 75 00 00 00 00 00 00` | 释放扫描会话 |

原厂 Mac 和 Linux 驱动在输出 150 dpi 时都请求设备以 300 dpi 采集。Linux 驱动在 USB
模式下把扫描设置命令头的保留字节置零。对 M1520D 请求 A4、150 dpi 灰度时，采集区
为 2496 × 3512 个样本。当前采集工具按这个格式请求 8 位灰度，裁掉额外的行和列，
再把每组 2 × 2 像素平均成一个输出像素。全零数据判为失败。

对照使用联想发布的 Linux 驱动 1.0-43。用模拟 USB 运行了原厂的几何和报文生成程序，
再逐字节核对了原型生成的会话和设置报文（可变时间字段除外）。模拟数据还验证了
分段 USB 读取、图像缩放、设备停止状态和全零数据。原厂 Linux 包可从
[联想领像驱动下载页](https://www.lenovoimage.com/index.php/services/servers_drivers?OS=Lin&ProCode=48002066&baseclass=0&cat_id=2&key_words=) 获取。

HTTP 监听器借鉴了 [brother-escl](https://github.com/grk/brother-escl)。许可证保存在
[`licenses/brother-escl-MIT.txt`](../licenses/brother-escl-MIT.txt)。
