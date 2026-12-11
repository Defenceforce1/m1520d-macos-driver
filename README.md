# Lenovo M1520D macOS 原生打印与扫描驱动

适用于通过 USB 连接的联想领像 **M1520D**（USB ID `17ef:56d0`），在 Apple 芯片 Mac 上以 ARM64 运行。原生安装包通过 macOS 的 CUPS 打印队列处理作业，驱动将栅格页面转换成 LHPL。扫描通过 macOS 的 ICA 模块按需打开，可另外启用局域网 AirPrint。

**0.19.6（构建 33）** 的设置 App 名为「领像 M1520D 打印与扫描」。原生安装包仅包含 CUPS 打印、ICA 扫描与设置 App 使用的辅助程序。覆盖安装沿用原有队列、扫描链接和 AirPrint 注册。

**0.19.3（构建 26）验收记录。** 正式安装后已在「预览」确认 A4 和双面选项，并从「打印机与扫描仪」的同一台设备打开扫描窗口。A4 概览选区已在实机核对。[验收记录](docs/0.19.3-audit.md)

0.19.6 在首次安装且 macOS 已开启打印机共享时自动开启 AirPrint。原有队列升级保留当前选择。系统共享关闭时，本机打印和扫描仍可使用，设置 App 会显示开启共享的方法。

## 安装 0.19.6

[下载安装包（Apple 芯片）](https://github.com/Defenceforce1/m1520d-macos-driver/raw/refs/heads/main/downloads/领像-M1520D-打印与扫描-macOS-Apple芯片-v0.19.6.pkg)。要求 macOS 27.2 或以上。打开打印机，接好 USB，双击安装包并完成管理员授权。安装器支持已有原生队列的覆盖升级。公开包使用临时签名，安装包未经 Developer ID 签名或 Apple 公证。公开包省略本机原厂图标；驱动会在安装队列时查找已安装的原厂图标。

安装包 SHA-256 为 `bbb0b7edca404439df63f0307774759871eb22b68ce1a2f0cd664a91b2ab77f3`。

0.19.6 修复了奇数页双面栅格作业丢失末页的问题。实机已核对三页打两份的四张输出、覆盖升级后保留 AirPrint 关闭状态，以及「图像捕捉」的 A4 选区、结果打开和定位。隔离副本还验证了首次安装的 iPhone 发现和关闭共享后的卸载清理。[0.19.6 验收记录与待验收项](docs/0.19.6-review.md)

0.19.4 的实机记录确认了 0.19.3 升级到 0.19.4、Mac USB 出纸、iPhone AirPrint 出纸，以及系统扫描入口保存一份 2480 × 3504、300 dpi 的彩色 JPEG。升级前后的 AirPrint 注册配置一致。扫描白纸文稿时，可在设置 App 的「扫描设置」开启「白底校色」。同一张纸的 21,124 个亮部采样点 RGB 中位数由 (226, 216, 255) 变为 (221, 221, 223)。此样张用于白底验证，照片色准仍待独立测量。实机使用带本机图标的安装包；公开包中的六个可执行文件去除签名后及设置脚本均与实装版本逐字节一致。

0.19.5 默认对彩色扫描启用白底校色。可在「扫描设置」关闭，已保存的选择在升级后继续生效。此版本改进了标准用户的队列设置授权、ICA 热拔插及扫描异常退出后的恢复，并在复印窗口增加了取消按钮。多页 PDF 建议保存到本机后再复制到 ExFAT 盘。[0.19.5 核验记录](docs/0.19.5-review.md)

## 兼容性与功能

| 功能 | 状态 |
| --- | --- |
| macOS 27.3、M4 Mac、USB | 实机验证 |
| A4 黑白单面、600 × 600 dpi | 实机验证 |
| 1200 × 600 dpi 高质量打印 | 已在实机输出线条样张。用 600 dpi 回扫确认两组较粗线条的间距和位置 |
| A4 自动双面、长边翻转 | 实机验证，正反面方向正常 |
| A4 自动双面、短边翻转 | 实机验证，沿短边上下翻时背面正向 |
| 图像旋转 180°、单面跳过空白页 | 在 macOS 队列和模拟 USB 上验证。长短边双面均保留空白页和原页序 |
| A4、Letter、A5、A6、JIS B5、JIS B6、Executive、16K（185 × 260 mm） | A4 已实机验证。八种纸型均通过模拟 USB 的 IPP 栅格测试，两档分辨率的报文尺寸与原厂驱动一致，距纸边 6 mm 的标记可保留 |
| 自定义纸张 | 宽 100–215.9 mm、长 127–297 mm，支持单面和两档分辨率。已通过 macOS 打印队列和模拟 USB 验证，实机走纸待验证 |
| 普通纸、再生纸、厚纸、标签纸 | 在 macOS 队列和模拟 USB 上核对四种介质类型。厚纸和标签纸仅支持单面。再生纸、厚纸和标签纸的实机走纸待验证 |
| 多份、草稿、独立省粉开关 | 省粉可与普通或高质量打印组合。实心黑块的栅格点覆盖率已对照原厂驱动验证 |
| 逐份打印 | macOS 打印队列已验证两份多页作业，并核对了页序 |
| 整体亮度、低／中／高灰阶浓度 | 已在 macOS 打印队列验证变亮、变暗、分段浓度和恢复默认 |
| 本次打印 | Mac 系统打印窗口的 PDF 菜单可把文稿送入 M1520D 本次打印窗口。省粉、亮度、分段浓度、旋转和跳过空白页只用于这份作业 |
| 原生打印设置窗口 | 支持省粉、亮度和灰阶预览、分段浓度、旋转与跳过空白页。沿用已有设置 |
| USB 打印状态 | 读取在线、缺纸、进纸失败、卡纸、开盖和一般设备故障。已在实机验证离线和进纸失败 |
| 缺纸等待和 USB 重连 | 已实机验证两种恢复路径。断开 USB 时接收作业，接回后自动送出。进纸故障期间保留后续作业，补纸并按「开始」后继续 |
| 重启后恢复等待作业 | 继续尚未开始 USB 输出的作业。已用模拟设备验证断电式终止、正常重启、暂停和取消，以及传输中断后防止自动重印 |
| 耗材 | 黑色碳粉与硒鼓剩余寿命百分比已从实机读取。低碳粉、更换碳粉盒和硒鼓寿命提醒通过模拟验证 |
| 设备维护 | 设置窗口可读写 1–30 分钟休眠时间并打印设备摘要。休眠写入与回读已实测，电脑端耗材复位已通过模拟 USB 测试 |
| 设备累计打印页数 | 读取打印机内置计数器。在实机上核对了一张双面纸增加两页 |
| AirPrint 局域网打印 | iPhone 实机发现并打印一页。Apple Raster 双面报文已用模拟 USB 验证 |
| 「图像捕捉」平板扫描、A4、灰度和彩色 | 支持 75、100、150、200、300、600 和 1200 dpi 输出。1200 档以 1200 × 600 dpi 采集，灰度已实机验证 |
| 原生 ICA 按需扫描 | 安装后可在「图像捕捉」中直接选择扫描仪。扫描接口仅供本机使用 |
| 黑白文稿和 PNG | 黑白文稿、彩色 PNG 和原有 JPEG 路径通过模拟 USB 和 eSCL 测试。已通过 ImageCaptureCore 保存黑白 PNG 和单页 PDF |
| 原生多页扫描和 PDF | 在 Mac 上逐页扫描、预览、排序、裁剪、删除和导出 PDF。已在实机采集、调整页序并导出两页，逐页裁剪通过软件测试 |
| macOS 28 | 目标系统。待正式版本可用后验证 |

自动双面适用于 A4 和 Letter。基础安装要求 macOS 27.2 或更新版本。此项目是社区驱动，适用机型为 M1520D。

## 与原厂驱动的差距

原厂 Mac 打印驱动列出的标准纸张、自定义纸张、分辨率、黑白输出、旋转、省粉、亮度、分段浓度、逐份打印、双面和跳过空白页均有对应功能。省粉、亮度、分段浓度、旋转和跳过空白页可在独立的 Mac 设置窗口中调整。

原厂扫描软件的逐页采集、预览、排序和合并 PDF 可在多页扫描窗口完成。硒鼓百分比和累计打印页数可在设置窗口的「设备信息」中查看。[联想扫描软件说明](https://iknow.lenovo.com.cn/detail/189859)

## 扫描

### 多页扫描和 PDF

1. 将 M1520D 通过 USB 连接到 Mac，打开 **M1520D** 设置 App，点工具栏的「扫描」。
2. 选择彩色、灰度或黑白文稿，以及 75、100、150、200、300、600 或 1200 × 600 dpi。黑白文稿可在扫描前调整阈值。将文稿字面朝下放在玻璃上，点窗口底部的「扫描一页」。换稿后点「扫描下一页」。

   扫描中可以点「取消扫描」。驱动会等设备结束本次采集，再让你继续扫描。已经扫好的页会保留。
3. 选中左侧页码可预览、调整顺序或删除该页。点「裁剪」并拖选保留区域，也可恢复整页。导出 PDF 时，每页使用裁剪后的实际尺寸。

多页扫描直接通过 USB 采集，无需启动 `Scan.command`。退出应用前请先导出，扫描列表只在当前会话保留。

如果 USB 重新接上后扫描仪一直提示忙，可在设备空闲时关机再开机，等面板就绪后重新扫描。

### macOS「打印机与扫描仪」和「图像捕捉」

用原生安装包装好驱动后，将 M1520D 通过 USB 连接到 Mac。

在「系统设置 → 打印机与扫描仪」中选择 **Lenovo M1520D (Native)**，点「打开扫描仪」。也可从 M1520D 设置 App 的「连接与共享」打开这页系统设置。这个入口使用 macOS 自带的扫描窗口。

打开「图像捕捉」，选择 **Lenovo M1520D**。点「显示详细信息」可选择彩色、灰度或黑白文稿，以及 75、100、150、200、300、600 或 1200 dpi。1200 档在 USB 上以横向 1200、纵向 600 dpi 采集。「图像捕捉」所需的方形像素由驱动复制纵向行生成。M1520D 设置 App 的扫描窗口会保留原始采集尺寸。

旧版 eSCL 扫描入口仍可用 `Scan.command` 临时启动。详见 [扫描开发记录](docs/scanning.md)。

支持 PNG 的 eSCL 客户端可直接取得无损 PNG，黑白文稿使用 1 位编码。「图像捕捉」也可将收到的扫描结果存为 PNG 或 PDF。macOS 可采用灰度传输，再生成黑白文稿文件。

## 复印

在 **M1520D** 设置 App 的工具栏点「复印」。将原稿字面朝下放在玻璃上，普通复印点一次「开始复印」就会扫描并提交到打印队列。可以在开始前调整份数或选择文本、照片模式。

双面、身份证和 N 合 1 都在这个窗口。双面按提示换页，选择长边或短边翻转。身份证横放在玻璃的原稿定位角，分别扫描正反面，确认同面预览后打印。N 合 1 每次添加一页，支持 2、4 或 9 页的版面，也可以打印未填满的版面。缩放、浓度、纸张和分辨率可在「更多设置」调整。

## 打印安装

先接好 USB 并打开 M1520D，再打开原生 `.pkg` 安装包，按 macOS 提示安装。打印时从系统打印窗口选择 **Lenovo M1520D (Native)**。在「打印机与扫描仪」中选择同一个设备可打开扫描仪。在 Finder 的「应用程序」中可打开 **领像 M1520D 打印与扫描** 调整设置、复印或扫描多页 PDF。退出设置 App 后，系统仍可打印和扫描。

本机打印和扫描由 macOS 按需调用。装有原厂设备图标的 Mac 会在新版打印队列上显示同一个图标。

从构建 17 的原生安装脚本开始，日常版只使用一条系统按需注册。开启 AirPrint 时它也负责 Bonjour 广播。关闭后只保留卸载清理规则，macOS 的「后台活动」中仍可能列出一项，空闲时无需运行 M1520D 进程。独立测试包不会安装或更改日常版的注册。

App 安装在固定路径 `/Applications/M1520D.app`。移动或重命名它也会触发卸载清理。卸载前请等待队列中的作业结束，退出 M1520D，再将「应用程序」里的 M1520D 移到废纸篓，或用 App Cleaner & Uninstaller 移除。打印滤镜和扫描模块会随 App 一起移除。若卸载工具列出 CUPS AirPrint 注册，请保留它，让系统在 App 移除后清理本驱动的队列、扫描链接和注册自身。升级或仍有作业时会推迟清理。0.19.6 在卸载时遇到挂起作业，或无法向 CUPS 确认队列状态，会保留文档和注册文件，退出本次开机的清理任务。处理完队列后，下次启动 Mac 时再检查并清理。空队列清理也会移除指向已卸载 App 的「本次打印」PDF 菜单链接。

在 macOS 27.3 上实测，关闭 AirPrint 后用 App Cleaner & Uninstaller 10.0.3 卸载构建 17 的独立副本，App 和安装收据先被移除，系统随即自动清理了测试队列、扫描链接和注册。详见[实测记录](docs/0.19.3-audit.md)。

如果卸载工具先停用或移除了注册，自动清理可能无法执行。可在「打印机与扫描仪」中移除 **Lenovo M1520D (Native)**，再到 Finder 的 `/Library/Image Capture/Devices/` 检查 `io.github.m1520d.settings.ica.app`。只移除指向已删除 M1520D App 的链接。

### 旧版 ZIP 的 IPP 服务

以下命令仅用于旧版预编译 ZIP。服务随当前用户登录启动，系统打印面板里的名称为 **Lenovo M1520D (Native)**。新版脚本将日志写入打印队列目录中的 `printer.log`，达到 2 MiB 时轮转，只留上一份 `printer.log.O`。

```sh
./scripts/setup.sh install
```

如果系统要求确认添加打印机，按 macOS 的提示操作。也可在「系统设置 → 打印机与扫描仪」中选择 IPP，地址填 `127.0.0.1:18631`，队列填 `ipp/print`，使用「隔空打印」。从打印面板选择打印机后，使用纸张大小、份数和双面选项。

```sh
./scripts/setup.sh status
./scripts/setup.sh uninstall
```

`./scripts/setup.sh status` 会输出 IPP 队列的状态和可读取的碳粉、硒鼓百分比。macOS 的耗材查看入口是「打印中心 → 打印机 → 打印机信息 → 耗材余量」。[Apple 打印中心使用指南](https://support.apple.com/zh-cn/guide/mac-help/mchl33bd189d/27/mac/27)

### 缺纸或 USB 断开

打印服务先把系统提交的 Apple Raster 或 PWG Raster 保存到本机队列，最多同时保留八个活动作业。USB 断开时可继续接收任务，接回后会自动发送。设备报告缺纸、进纸失败、卡纸或开盖时，尚未送进 USB 的任务会等待设备恢复。在等待时也可从打印队列取消任务。

新版将已接收的等待作业和选项保存在本机私有队列目录。服务或 Mac 重启后，尚未开始 USB 输出的作业会恢复。手动暂停的作业仍等待释放，已取消的作业会移除。如果服务在开始 USB 输出后中断，队列会将该作业报告为中止，待核对纸上页码后可按需重打。

补纸后如果设备仍提示进纸故障，可按机身「开始」键一次。实机测试中，按键后先前已交给打印机的测试页和 Mac 队列里等待的测试页各出了一张。空托盘可能直到开始进纸时才报错，先看恢复后的出纸情况再补打。[联想 M1520D 用户手册，第 82 页](https://pro.lenovoimage.com/Manuals/M100_Series_Manuals_20210518102743.pdf#page=87)

每页的 USB 传输完成后才增加驱动的完成页数。单面作业跳过的空白页不计入其中。「本次打印」会在提交前移除能确认的 PDF 空白页，Mac 队列据此计数。直接从其他应用提交时，Mac 队列仍可能按原稿统计。传输中断时，队列报告 USB 错误并保留已传输页数，重连后继续下一份作业。已开始传输的任务请核对纸上的页码后按需重打。已用模拟 USB 核对第一页中断时计零页、第二页中断时计一页。

如果 macOS 拦截下载的预编译程序，可以从源码在本机编译。安装脚本在当前用户的 `Library/Application Support/Lenovo M1520D Native` 目录保存服务日志。

## 本次打印

安装后，在任意 App 用 **⌘P** 打开系统打印窗口，从左下角「PDF」菜单选「M1520D 本次打印」。该入口接收系统排版后的 PDF。在 M1520D 窗口确认纸张、介质、份数和双面，也可为该作业调整省粉、亮度、灰阶浓度、旋转和跳过空白页。完成后由系统的 **Lenovo M1520D (Native)** 队列打印。也可在设置窗口直接点「本次打印」并选择现有 PDF。

使用旧版 ZIP 安装队列时，可用 `./scripts/setup.sh pdf-workflow-install` 单独添加 PDF 菜单入口。普通的系统「打印」按钮继续使用已保存的驱动设置。

## 打印设置窗口

打开 **M1520D** 设置 App，在「打印默认设置」中可以展开「省粉模式」「亮度与灰阶」「布局与纸张处理」。灰阶预览使用与驱动相同的亮度和浓度曲线。在相应分组点按保存，后续作业会读取新值，无需重启服务。

窗口顶部的「设备信息」直接从 USB 读取黑色碳粉、硒鼓剩余寿命和设备累计打印页数，无需安装打印队列。原生队列也向 macOS 打印中心提供碳粉和硒鼓余量，系统查询耗材时会按需刷新。双面打印按面计数，设备可能在作业送达后稍晚更新计数。等机器出纸后可点「刷新」查询。暂时读不到的值显示为「—」。

展开「设备维护」，点「读取」获取当前休眠时间。可在 1–30 分钟范围内调整，保存后会从打印机回读确认。设备摘要可通过 Mac 打印窗口打印或存成 PDF。更换新耗材后，可选择复位碳粉盒或硒鼓，并确认操作。机身原厂配置页和面板复位方法仍可在「机身按键操作」查看。[联想 M1520D 用户手册，第 82 页](https://pro.lenovoimage.com/Manuals/M100_Series_Manuals_20210518102743.pdf#page=87)

从原来的系统打印面板提交文稿，并在「介质和质量」和「布局」中选择纸张、打印质量和双面。终端命令 `tone`、`pages`、`toner` 与设置窗口使用同一份配置，各分组可独立保存。[Apple 打印面板说明](https://support.apple.com/zh-cn/guide/mac-help/-mh26678/mac)

从源码构建原生版时运行 `make deps` 和 `make settings-native`。生成的设置 App 位于 `build/native/M1520D.app`。

## 高质量打印

在 macOS 打印面板中将打印质量选为「高」。也可从终端提交文件：

```sh
lp -d Lenovo_M1520D_Native -o print-quality=5 document.pdf
```

普通质量使用 600 × 600 dpi。驱动接受 1200 × 600 dpi 的 PWG Raster，也接受客户端生成的 1200 × 1200 dpi Apple Raster。处理 Apple Raster 时，驱动先合并相邻的两行，再做半色调处理，最终以 1200 × 600 dpi 送入打印机。实际输出分辨率依客户端提交的栅格数据决定。

## 自定义纸张

原生驱动通过新版 `.pkg` 覆盖升级，沿用已有队列及共享选择。

在打印对话框选择「Lenovo M1520D (Native)」，从「纸张大小」打开「管理自定大小」。输入纸张短边宽度 100–215.9 mm、长边长度 127–297 mm，四边各预留至少 4.2 mm。放入对应尺寸的纸并选择单面。macOS 队列可能按整磅值换算尺寸，存在不足 0.4 mm 的取整差异。[Apple 自定纸张大小说明](https://support.apple.com/zh-cn/guide/mac-help/mchlp15541/mac)

## 纸张类型

更新后，在 macOS 打印面板的纸张类型中选择普通纸、再生纸、厚纸或标签纸，并放入对应的纸。厚纸和标签纸使用单面。普通纸和再生纸可在 A4 或 Letter 上自动双面打印。

通过 IPP 直接提交作业时，系统可能先接收纸张与双面选项互相冲突的作业。驱动会在发送打印数据前拦下它，队列会标记该作业出错。可取消这条作业并用支持的纸张和介质重新提交。

也可在终端选择纸张类型。下例使用厚纸单面打印。`Stationery` 表示普通纸，`StationeryRecycled` 表示再生纸。

```sh
lp -d Lenovo_M1520D_Native -o MediaType=StationeryHeavyweight -o sides=one-sided document.pdf
```

## 亮度和灰阶浓度

安装原生包后运行以下命令，之后从 macOS 打印面板或 AirPrint 照常提交作业。

```sh
/Applications/M1520D.app/Contents/Resources/setup.sh tone -30 0 2 0
```

四个数依次控制整体浓淡、浅灰浓度、中间调浓度和深灰浓度。整体浓淡范围为 −100 到 100，负值变亮，正值变暗。三段浓度各为 −3 到 3，正值加深对应的灰阶。上例让整体偏亮，同时加深中间调。

设置保存为本机打印队列的默认值。后续作业会读取新值，无需重启服务。运行 `/Applications/M1520D.app/Contents/Resources/setup.sh tone` 可查看当前设置，运行 `/Applications/M1520D.app/Contents/Resources/setup.sh tone 0 0 0 0` 可恢复默认。曲线根据原厂驱动的灰阶输出测量拟合，保留纸白和纯黑。客户端已经转换成纯黑白的内容没有灰阶可供调节。

## 省粉

安装原生包后运行 `/Applications/M1520D.app/Contents/Resources/setup.sh toner on`，随后用普通或高质量照常打印。`off` 可在各质量档关闭省粉，`auto` 恢复只有草稿档省粉的默认行为。运行 `/Applications/M1520D.app/Contents/Resources/setup.sh toner` 查看当前设置。设置会保存，后续作业立即使用。

独立省粉模式根据原厂两档分辨率下的实心黑块样张校准栅格点覆盖率。实际碳粉消耗仍取决于文档内容和打印机本身。

## 图像旋转和跳过空白页

安装原生包后运行以下命令，之后从原来的打印面板提交作业。

```sh
/Applications/M1520D.app/Contents/Resources/setup.sh pages 180 on
```

第一个参数为 `0` 或 `180`，控制页面图像的旋转角度。第二个参数为 `off` 或 `on`，控制单面作业是否跳过空白页。双面作业保留空白页，维持正反面配对。设置会保存，无需重启打印服务。

运行 `/Applications/M1520D.app/Contents/Resources/setup.sh pages` 可查看当前设置，运行 `/Applications/M1520D.app/Contents/Resources/setup.sh pages 0 off` 可恢复默认。

逐份打印由 macOS 队列按整份排列页面。使用终端时，可通过以下命令打印两份。

```sh
lp -d Lenovo_M1520D_Native -n 2 -o Collate=True \
  -o multiple-document-handling=separate-documents-collated-copies document.pdf
```

## AirPrint 局域网打印

原生安装包使用同一个 CUPS 队列处理 AirPrint。在「系统设置 → 通用 → 共享」开启打印机共享，再到 **M1520D** 设置 App 的「连接与共享」打开 AirPrint。macOS 会在局域网发布 **Lenovo M1520D (AirPrint)**。设置 App 退出后仍可从 iPhone 或 iPad 打印。关闭 AirPrint 会撤掉该设备的 Bonjour 广播和队列共享，保留卸载清理规则，不更改 Mac 的全局共享开关。

旧版 IPP 服务使用以下命令开启 AirPrint。

```sh
./scripts/setup.sh install --airprint
```

在同一局域网的 iPhone、iPad 或另一台 Mac 上，从打印面板选择 **Lenovo M1520D (AirPrint)**。
保持连接打印机的 Mac 登录且未睡眠。局域网客户端可直接提交打印，适合在受信任的局域网中开启。
运行 `./scripts/setup.sh install` 可切回仅本机打印。扫描继续通过 Mac 自带的「图像捕捉」使用。

同一台 Mac 向 AirPrint 服务提交两次相同的单页 600 dpi 作业，IPP 响应均约 0.1 秒。设备累计页数分别在首张约 24 秒和紧接着一张约 9 秒时读到更新。这是设备计数变化的时间，手机渲染、网络上传和纸张落入出纸托盘的时间需另行测量。

## 构建和验证

在 Apple 芯片 Mac 上安装 Xcode 命令行工具后，在项目目录运行：

```sh
make deps
make all scan settings
make test test-status
./build/m1520d-printer probe
```

可在安装前启动一个临时 IPP 服务：

```sh
./build/m1520d-printer serve ./build/temporary-spool 28631
```

在另一个终端验证 IPP 可达性：

```sh
ipptool -t ipp://127.0.0.1:28631/ipp/print /usr/share/cups/ipptool/get-printer-attributes.test
```

`tests/test_document.py` 可生成带页码标签的 A4 测试 PDF。`make test` 检查纸张尺寸、类型和两档分辨率的 LHPL 报文，以及亮度调节、各灰阶段和黑白端点。`make test-status` 检查 IEEE 1284 状态报文中的故障、碳粉与硒鼓百分比、累计打印页数和缺失字段，也用模拟 USB 核对休眠回读和两类耗材复位。运行 `./build/m1520d-device-info` 可直接读取 JSON，其中 `-1` 表示设备未提供该数值。

## 正式分发

原生包可通过以下命令使用钥匙串中的两张 Developer ID 证书签名并公证。生成的包可作为 GitHub Release 附件分发，随版本提供 SHA-256。

```sh
make settings-native
./scripts/build-native-installer.sh --notarize \
  'Developer ID Application: Your Name (TEAMID)' \
  'Developer ID Installer: Your Name (TEAMID)' m1520d-notary ./M1520D.pkg
```

### 旧版 ZIP 与 DMG

社区 ZIP 中的应用使用临时签名。要制作正式签名的 DMG，准备有效的 Developer ID Application 签名证书，以及通过 `xcrun notarytool store-credentials` 保存在钥匙串的公证配置。对解压后的完整安装包运行以下命令，输出路径放在安装包目录之外。

```sh
./scripts/notarize-release.sh ./m1520d-macos-driver-0.18.1-arm64 \
  ./m1520d-macos-driver-0.18.1-arm64.dmg \
  'Developer ID Application: Your Name (TEAMID)' m1520d-notary
```

脚本为应用、内置工具和独立可执行文件签名，提交 DMG 公证，贴附并验证票据。Apple 接受公证后才生成目标文件。[Apple 公证文档](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

## 源码来源和许可证

LHPL 封装格式参考 [Ricoh Universal DDST/GDI Driver Suite](https://github.com/ankitsingh99/ricoh-universal-ddst-driver/tree/13cd1e71a0920853c609e25a692bed8fbc010e37)，保留上游 MIT 许可证。JBIG-KIT 源码及其版权和许可证在 `vendor/jbig/`。本项目新增代码采用 GPL-3.0-or-later。驱动实现由 [PAPPL](https://github.com/michaelrsweet/pappl)、[libusb](https://github.com/libusb/libusb) 和 [OpenSSL](https://github.com/openssl/openssl) 提供依赖，许可证在 `licenses/`。

预编译程序的对应源码包含本项目的源文件、构建脚本及 `scripts/` 下的 PAPPL 补丁。`make deps` 会取回 [PAPPL 1.4.13](https://github.com/michaelrsweet/pappl/tree/33e5c2fd340d4b65631e60df235ae744551df8d5)、[libusb 1.0.30](https://github.com/libusb/libusb/releases/tag/v1.0.30) 和 [OpenSSL 3.5.10](https://github.com/openssl/openssl/releases/tag/openssl-3.5.10) 的源码，并验证版本或 SHA-256。
