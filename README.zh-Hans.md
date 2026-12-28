<p align="center">
  <img src="Resources/TraceHalo-AppIcon-Source.png" width="120" height="120" alt="TraceHalo 图标">
</p>

<h1 align="center">TraceHalo</h1>

<p align="center">
  一款免费、开源、专为 Mac 设计的系统监控工具。
</p>

<p align="center">
  <img alt="Beta" src="https://img.shields.io/badge/状态-Beta-f0a43c">
  <img alt="源码版本" src="https://img.shields.io/badge/源码版本-v0.2.3-4f8cff">
  <img alt="macOS 14+" src="https://img.shields.io/badge/macOS-14%2B-202733">
  <img alt="许可证" src="https://img.shields.io/badge/许可证-Apache--2.0-56b37f">
</p>

<p align="center">
  <a href="README.md">English</a> · <strong>简体中文</strong>
</p>

## v0.2.3 Beta

**v0.2.3 Beta（build 62）** 新增按应用查看网络流量、菜单栏上下行网速和「大文件与旧文件」。收起菜单栏面板后图表暂停刷新，保存历史记录时只重新编码有变化的日期。[升级说明](docs/releases/v0.2.3.md)

## 一眼看懂你的 Mac

TraceHalo 在「实时监控」首页集中显示系统状态和实时读数。点卡片即可在首页展开详情，也可以在菜单栏常驻一小块实时状态。

- 查看 CPU、GPU、内存、存储、网络、风扇和温度
- 找到高负载 CPU 核心和高占用进程
- 查看磁盘空间、读写活动和系统能够提供的设备健康信息
- 查看显示器、显卡、键盘、鼠标和触控板信息
- 在 MacBook 上查看电量、充电状态、循环次数和电池健康
- 查看应用图标、版本和磁盘占用，卸载时选择保留哪些本机数据
- 在「系统工具 → 大文件与旧文件」按大小和日期查找文件，核对所选项目后移到废纸篓。[功能说明](docs/large-files.md)
- 自由选择菜单栏显示哪些信息
- 支持简体中文、英文，以及浅色和深色外观

如果 macOS 或硬件没有提供某项数据，TraceHalo 会明确显示“不可用”，不会用猜测值冒充真实数据。

TraceHalo **不会自动删除文件或清空废纸篓**，也不包含 SSD TRIM 管理、风扇控制、按键记录或鼠标轨迹记录。

## 界面预览

### 自定义菜单栏监控

从「实时监控」顶部打开「菜单栏布局」，选择要显示的内容并查看预览。

在「状态区」的实时预览下方可以设置「网络上下行」。新布局默认上排显示上传、下排显示下载。已有布局保持不变，点「添加网速」即可加入。可切换单向、并排、短标签、速率单位和迷你图，在「高级自定义」中调整顺序或移除。精简模式只显示排在首位的可见组件。

默认汇总活跃物理网卡，避免重复计算 VPN 流量。也可选择单个接口。尚未取得速率或指定网卡断开时显示「—」，测得空闲时显示 0。KB/s 和 MB/s 沿用首页的 1024 进制，1 Mbps 为每秒 1,000,000 比特。

![TraceHalo 菜单栏配置](docs/images/zh-Hans/live-monitor.png)

### 查看哪些应用正在使用网络

打开侧栏的「网络监控」，「本次有流量」会在应用首次产生流量后将它加入列表。应用暂时空闲时网速归零，条目保留到 TraceHalo 退出。选择「全部」可按需查看完整的运行应用名单。点击列标题切换排序，也可搜索应用、进程名或 PID。「实时监控」和菜单栏的网络详情显示实时前五名。

TraceHalo 启动时在后台预热应用流量缓存，每五秒读取一次 macOS 的进程收发字节数。流量列表可见时，每两秒刷新一次。系统唤醒或读取失败时，保留并标注上次成功采样的时间。代理和 VPN 可能代其他应用收发数据，因此进程速率之和可能与网卡总速率不同。

### 查看存储和磁盘活动

查看剩余空间、卷信息、当前读写速度和最近的 I/O 变化。

![TraceHalo 存储页面](docs/images/zh-Hans/storage.png)

### 从菜单栏展开详情

关闭主窗口后，菜单栏监控仍会继续运行。

<p align="center">
  <img src="docs/images/zh-Hans/menu-bar.png" width="282" alt="TraceHalo 菜单栏监控">
</p>

## 下载和安装

TraceHalo 需要 **macOS 14 或更高版本**。

1. 打开 [Releases 下载页面](https://github.com/ShawnShoper/TraceHalo/releases)。
2. 选择已公开发布的版本，下载 `TraceHalo-<version>-arm64-x86_64.dmg` 及其同名 `.sha256` 文件。同一版本的 ZIP 和 TAR.GZ 包含同一个已验证 App。
3. 按分发指南校验下载文件。升级时，先用「彻底退出 TraceHalo」关闭旧版。打开 DMG 后，把 **TraceHalo.app** 拖入「应用程序」文件夹。[分发指南](DISTRIBUTION.md)
4. 从“应用程序”文件夹启动 TraceHalo。

已公开发布安装包的版本以 Releases 页面为准。

### 遇到“Apple 无法验证 TraceHalo”怎么办？

不要绕过警告，也不要关闭 macOS 安全功能。当前公开 Release 必须同时具备有效 Developer ID 签名、App 与 DMG 两阶段 Apple 公证 `Accepted`、DMG 及其内部 App 可独立验证的 ticket，以及匹配的 SHA-256。请先确认文件来自官方 Releases 页面且校验值一致；如果仍出现警告，请提交具体文件名和 macOS 版本。

维护者可通过 `make release-local` 生成本地测试包。随包生成的 `release-manifest.txt` 会记录 `Signing mode: adhoc`。

## 第一次使用

1. 打开「实时监控」，点资源卡片查看详情。
2. 从「实时监控」顶部打开「菜单栏布局」，选择要展示的模块，再开启菜单栏显示。
3. 打开“设置”，选择应用语言、外观、刷新频率和温度单位。
4. 打开“散热”。如果风扇或温度需要额外访问，TraceHalo 会说明可以启用的只读方案。
5. 关闭主窗口，之后可以直接从菜单栏使用 TraceHalo。

如果想完全停止 TraceHalo，请使用“彻底退出 TraceHalo”，或者菜单栏面板底部的电源按钮。关闭窗口和 `Command-Q` 会继续保留菜单栏监控，这是当前产品的预期行为。

## 常见问题

<details>
<summary><strong>为什么看不到风扇或温度？</strong></summary>

不同 Mac 开放的传感器不同。TraceHalo 只显示能够可靠读取的数据。在支持的设备上，如果普通方式无法读取，它会提供可选的只读传感器服务。
</details>

<details>
<summary><strong>为什么台式 Mac 没有电池页面？</strong></summary>

检测不到内置电池时，TraceHalo 会自动隐藏仅适用于电池的页面。如果 macOS 没有提供可信的整机输入功率，应用也不会显示估算值。
</details>

<details>
<summary><strong>TraceHalo 会记录键盘或鼠标操作吗？</strong></summary>

不会。TraceHalo 只读取设备信息，不记录按键，也不追踪鼠标移动。
</details>

<details>
<summary><strong>TraceHalo 会上传我的系统信息吗？</strong></summary>

应用没有遥测上传功能，监控数据保留在本机。系统报告只有在你主动保存时才会导出，并且默认隐藏敏感标识。
</details>

<details>
<summary><strong>怎么切换语言？</strong></summary>

打开“设置 → 应用语言”。默认跟随 macOS；不支持的系统语言会自动使用英文，也可以手动选择 English 或简体中文。
</details>

## 隐私与问题反馈

普通监控功能只读。系统修改需要先审阅并确认。卸载默认保留本机数据，选择清理时只把勾选的文件移到废纸篓。识别到厂商卸载器时，TraceHalo 会提示厂商提供的卸载入口。 首次启动会按需引导配置卸载权限，可稍后在「设置 → 卸载权限」继续。已配置后无需在每次卸载时重复打开系统设置；系统要求的管理员验证和最终移除确认仍保留。 数据查找会参考签名组件、共享群组、安装收据和脚本中的固定路径。全选包含共享、归属未确认及保存内容的候选项，并明确标注归属和清理影响；移动前还需在可滚动的完整清单中再次确认。查找有范围和权限限制，不能保证发现全部历史数据。详见[数据查找与清理边界](docs/application-data-discovery.md)。

反馈问题时，请提供 Mac 型号、macOS 版本、发生问题的页面，以及数据是“缺失”还是“错误”。请勿公开未经脱敏的序列号、网络地址、个人文件路径或系统报告。

源码构建和测试说明请查看[开发指南](DEVELOPMENT.md)，安装包签名和校验说明请查看[分发指南](DISTRIBUTION.md)，参与项目请查看[贡献指南](CONTRIBUTING.md)。

## 开源许可证

TraceHalo 使用 [Apache License 2.0](LICENSE)。

TraceHalo 为独立实现，与 Sensei、Cindori 不存在隶属或授权关系，也没有使用其私有源代码。
