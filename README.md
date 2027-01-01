# [LCPlus](https://github.com/igarashikenshin/LCPlus)

LCPlus 为 LiveContainer 提供可分页的应用网格、文件夹和侧边栏。当前版本适配 **LiveContainer 3.8.18+**，同时保留 **3.8.16** 的旧版列表支持。

[下载最新版](https://github.com/igarashikenshin/LCPlus/releases/latest) · [安装与启用](#安装与启用) · [使用教程](#使用教程) · [常见问题](#常见问题)

## 安装与启用

下载 [LCPlus.dylib](https://github.com/igarashikenshin/LCPlus/releases/latest/download/LCPlus.dylib)，保存到 iOS「文件」。升级时先停用之前的 LCPlus 和诊断版。**下表只选一种安装方式**，避免同一进程重复加载。

| LC 版本和使用场景 | 文件位置 | 启用方式 |
| --- | --- | --- |
| 3.8.18+，需要单任务侧边栏 | `Tweaks/global/LCPlus.dylib` | 在模块管理中进入小写的 `global` 文件夹后导入，开启「向 LiveContainer 加载模块」 |
| 3.8.18+，只使用主界面和多任务 | `Tweaks/UIAddOns/LCPlus.dylib` | 打开「设置 → 插件管理」，开启「启用插件」和「外部插件」下的 LCPlus |
| 3.8.16 旧版 | `Tweaks/LCPlus.dylib` | 在模块根目录导入，开启「向 LiveContainer 加载模块」 |

以上路径从「文件 → 我的 iPhone → LiveContainer」开始。没有 `global` 时可自行创建。找不到「向 LiveContainer 加载模块」时，在 LC 设置底部连续轻点版本信息 5 次，显示开发者选项。

完全退出并重启 LC，进入应用页，长按右下角最下方的按钮打开 LCPlus 设置。通过 UIAddOns 安装的用户也可以点「插件管理」中的 LCPlus 名称。

## 项目截图

<p align="center">
  <a href="docs/screenshots/grid-light.webp"><img src="docs/screenshots/grid-light.webp" width="19%" alt="应用网格（浅色）"></a>
  <a href="docs/screenshots/folder-light.webp"><img src="docs/screenshots/folder-light.webp" width="19%" alt="文件夹（浅色）"></a>
  <a href="docs/screenshots/layout.webp"><img src="docs/screenshots/layout.webp" width="19%" alt="自订布局"></a>
  <a href="docs/screenshots/sources.webp"><img src="docs/screenshots/sources.webp" width="19%" alt="应用源与更新"></a>
  <a href="docs/screenshots/settings-light.webp"><img src="docs/screenshots/settings-light.webp" width="19%" alt="边缘手势设置"></a>
</p>
<p align="center">
  <a href="docs/screenshots/grid-dark.webp"><img src="docs/screenshots/grid-dark.webp" width="19%" alt="应用网格（深色）"></a>
  <a href="docs/screenshots/folder-dark.webp"><img src="docs/screenshots/folder-dark.webp" width="19%" alt="文件夹（深色）"></a>
  <a href="docs/screenshots/menu.webp"><img src="docs/screenshots/menu.webp" width="19%" alt="应用长按菜单"></a>
  <a href="docs/screenshots/detail.webp"><img src="docs/screenshots/detail.webp" width="19%" alt="应用详情"></a>
  <a href="docs/screenshots/settings-dark.webp"><img src="docs/screenshots/settings-dark.webp" width="19%" alt="液态边框设置"></a>
</p>

## 使用教程

### 找到设置和应用源

应用页右下角有两个按钮。上方按钮打开「应用源与更新」，下方按钮的图标会随当前模式变化。

| 下方按钮 | 轻点 | 长按 |
| --- | --- | --- |
| 齿轮 | 打开 LCPlus 设置 | 打开 LCPlus 设置 |
| 列表（3.8.16 或 3.8.19+ 原生列表） | 切换到 LC 原生列表 | 打开 LCPlus 设置 |
| 四宫格 | 切换到 LC 原生网格 | 打开 LCPlus 设置 |
| 九宫格 | 返回 LCPlus 网格 | 打开 LCPlus 设置 |

进入「LCPlus 设置 → 网格设置」，可以调整每行图标数量、图标大小、名称显示、顶部间距、深浅色外观和背景。

### 整理主屏幕和文件夹

1. 在 LiveContainer 3.8.18 和 3.8.19 的 LCPlus 网格中，轻点右上角的四宫格按钮直接进入编辑布局。切回 3.8.19 原生界面后，右上角仍可选择网格或列表。3.8.16 从原生排序菜单选择「自订」。
2. 按住 App 或文件夹拖到目标位置。要跨页移动，将图标拖到屏幕左边缘或右边缘，稍停片刻，翻页后移回页面内再松手。要连续跨页，每翻一页后先离开边缘，再拖回边缘。
3. 点右上角的勾号结束整理。3.8.16 点「完成」返回网格。

在 3.8.18+ 主 LC 中，从手动布局切回原生网格时，LCPlus 会更新 LC 的应用顺序。文件夹在原位置展开，成员按文件夹内的顺序连续排列。自动按名称或时间排序以及安装进行中会跳过同步。

| 想做什么 | 操作 |
| --- | --- |
| 创建文件夹 | 长按 App →「移至文件夹」→「新建文件夹」，输入名称 |
| 加入已有文件夹 | 长按 App →「移至文件夹」→ 选择目标文件夹 |
| 调整文件夹内顺序 | 长按含有多个 App 的文件夹 →「整理文件夹」，拖动图标调整顺序 |
| 移出一个 App | 打开文件夹，长按 App →「移至文件夹」→「移出文件夹」 |
| 重命名或解散文件夹 | 长按文件夹，选择「重命名文件夹」或「解散文件夹」 |
| 打开 LC 原生应用设置 | 长按 App →「应用设置」 |
| 更换 App 名称或图标 | 长按 App →「自定义外观」→「修改名称」或「更换图标」。恢复原样也在同一菜单中操作 |

### 使用侧边栏

**iPad 原生窗口模式**下，LCPlus 自动停用侧边栏、液态边框和边缘手势，由 iPadOS 管理窗口。切回 LC 的虚拟窗口模式并打开虚拟窗口后，侧边栏会自动恢复。

进入「LCPlus 设置 → 侧边栏 → 唤出方式」选择手势，然后打开一个 App 试用。

- **液态边框**　从边框向屏幕内侧滑动展开列表。要移动边框，长按约半秒，等它变成冰晶球后拖到目标位置，松手即可贴边。
- **边缘手势**　从选定的屏幕边缘向内滑动。起滑位置决定列表的展开高度。

轻点列表中的 App 即可切换。单任务模式下可调整缩放、旋转或进入画中画。虚拟窗口模式下，轻点前台 App 可将窗口最小化，点右侧的「×」可关闭应用。

### LCPlus 更新提醒

「LCPlus 设置 → 关于 → LCPlus 更新提醒」默认开启。打开 LC 或回到前台时，插件通过 GitHub 检查正式版，成功后 24 小时内不重复检查。可以查看发布页、稍后再看、忽略此版本或关闭提醒。重新开启开关会清除已忽略的插件版本。插件不会自动安装。

### 安装和更新 App

- **从应用源安装**　首次读取时会将 [AltGallery](https://raw.githubusercontent.com/bebound/AltGallery/refs/heads/master/all-apps.json) 加入 LC 原生来源列表，已有来源会保留。进入「探索 → 软件源」，点「＋」添加来源或恢复 AltGallery，左滑删除。删除后不会自动加回。点网格右下角上方的按钮，打开「应用源与更新」。轻点 App 查看详情、截图和版本说明，再确认安装或更新。商店会按来源声明的最低 iOS 版本筛选，优先展示兼容的最新版本。来源未标明系统要求时仍会显示。
  - **探索**　浏览所有来源应用，按名称、开发者、包名、来源或标签搜索。右上角可以切换为按更新日期排序。
  - **分类**　按来源提供的分类和标签浏览。一个 App 可属于多个分类，未提供标签的 App 归入「未分类」。支持读取应用条目的 `category`、`categories`、`tag` 和 `tags`。
  - **更新**　只显示本机有新版的 App，可查看当前版本、可用版本和更新说明。同包名有多个副本时，只要有可见副本需要更新，商店就列出一次。网格会分别标出需要更新的副本。来源未变时，60 秒内重新打开商店会沿用上次成功结果，下拉可立即刷新。左滑 App 选择「忽略更新」后，更新列表和网格角标会隐藏该应用的后续提醒。点右上角「已忽略」可搜索并恢复提醒。在「探索」中仍能手动更新。
- **从文件安装**　在 iOS「文件」中选中 IPA，点「分享」并选择 LiveContainer。LCPlus 读取到安装进度后，会在网格图标上显示进度圆环。
- **GitHub 下载**　在「LCPlus 设置 → 应用与显示 → GitHub 下载」选择「直连」（默认）或「GHProxy」。启用后，公开的 GitHub Release 和 Raw 文件链接会发送给第三方 [ghproxy.net](https://ghproxy.net/)。代理下载失败时自动直连重试一次。带凭证或签名参数的链接、其他来源、应用源索引和图片仍走直连。请只安装可信来源的应用。
- **同包应用**　由 LiveContainer 处理安装确认，LCPlus 不再预选安装方式。

### 备份与恢复

在「LCPlus 设置 → 数据管理」中操作。备份包含网格布局、文件夹、侧边栏屏蔽名单、自定义名称和图标。**应用安装包和应用内数据需要另行备份。**

1. 点「备份 LCPlus 设置」，将备份保存到「文件」。
2. 换设备时，先在 LC 中恢复应用并安装 LCPlus，再点「恢复 LCPlus 设置」，选择之前保存的文件。
3. 如需重置插件，先导出备份，再点「清除设置与缓存」。此操作会重置 LCPlus 设置。

## 常见问题

**升级后只有 LC 原生网格，找不到插件设置？**

请对照安装表检查当前 LC 版本的加载目录和开关。3.8.16 升级后需调整文件位置并重新检查加载开关。

**单任务打开 App 后没有侧边栏？**

UIAddOns 只在 LC 主界面加载。3.8.18+ 需要单任务侧边栏时，请停用 UIAddOns 中的副本，改用上表中的全局模块方式。确认目标 App 允许加载模块，完全退出并重新打开 LC 和该 App。

**点击液态边框没有反应？**

从边框向屏幕内侧滑动即可展开。长按用于调整位置。

**右上角的布局按钮打开了 LC 原生编辑界面？**

轻点右下角的九宫格按钮回到 LCPlus 网格，再点右上角的四宫格布局按钮。

## 实现与上游仓库

LCPlus 使用 Objective-C 和 UIKit 实现，将应用网格、侧边栏和应用源管理编译为一个 `LCPlus.dylib`，无需修改应用 IPA。

- 侧边栏基于 [oilycn/LCSwitcher](https://github.com/oilycn/LCSwitcher)，原代码采用 [MIT 许可](LICENSE)。
- 应用网格源自 [Kan9e/LCGridLayout](https://github.com/Kan9e/LCGridLayout)，基于 [vaeann 维护的分支](https://github.com/vaeann/LCGridLayout) 继续开发。
- 宿主项目为 [LiveContainer/LiveContainer](https://github.com/LiveContainer/LiveContainer)。

2026 年 12 月 15 日至 22 日，LCPlus 将 LCGridLayout 0.0.6 与侧边栏合并，调整了网格排序、文件夹交互和图标缓存，加入应用源管理与安装进度显示。合并版本按 [GNU AGPL-3.0](Grid/LICENSE-AGPL-3.0) 分发。分发插件时请一并提供对应源码、构建脚本和许可声明。
