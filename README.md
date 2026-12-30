# [LCPlus](https://github.com/igarashikenshin/LCPlus)

LCPlus 是一款仅适用于 **LiveContainer 3.8.18 及以上版本** 的 iOS 插件。它将应用列表显示为可分页的图标网格，并提供侧边栏，让你在运行应用时直接切换窗口、调整缩放或进入画中画。

[下载最新版](https://github.com/igarashikenshin/LCPlus/releases/latest) · [安装与启用](#安装与启用) · [使用教程](#使用教程) · [常见问题](#常见问题)

## 安装与启用

以下步骤以 **LiveContainer 3.8.18 和 LCPlus 1.0.8** 为例。

1. 在 iPhone 上下载 [LCPlus.dylib](https://github.com/igarashikenshin/LCPlus/releases/latest/download/LCPlus.dylib)，保存到「文件」。
2. 打开 LiveContainer（下称 LC）→「设置」→「插件管理」，打开「启用插件」。升级前停用之前的 LCPlus 和诊断版，避免重复加载。
3. 在「文件」→「我的 iPhone」→ LiveContainer → Tweaks → UIAddOns 中放入 `LCPlus.dylib`。如果没有 `UIAddOns` 文件夹，先打开一次「插件管理」。
4. 回到「插件管理」，确认「外部插件」下的 LCPlus 已启用。完全退出并重新打开 LC。
5. 点「外部插件」中的 LCPlus 名称进入设置，也可以长按应用页右下角最下方的按钮。

> UIAddOns 用于 LC 主界面。仅通过这个目录安装时，单任务客体进程中的侧边栏可能不可用。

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
| 四宫格 | 切换到 LC 原生网格 | 打开 LCPlus 设置 |
| 九宫格 | 返回 LCPlus 网格 | 打开 LCPlus 设置 |

进入「LCPlus 设置 → 网格设置」，可以调整每行图标数量、图标大小、名称显示、顶部间距、深浅色外观和背景。

### 整理主屏幕和文件夹

1. 在 LCPlus 网格中，点应用页右上角的布局按钮，选择跟随 LC 网格顺序、名称升序、名称降序、最近打开、安装时间或自订。点「自订」进入整理窗口。
2. 按住 App 或文件夹拖到目标位置。要跨页移动，将图标拖到屏幕左边缘或右边缘，稍停片刻，翻页后再松手。
3. 点「完成」退出整理。切换排序方式后，再点「自订」可恢复自己的分页和文件夹。

在主 LC 中点四宫格切回原生网格时，LCPlus 会更新 LC 的应用顺序。文件夹在原位置展开，成员按文件夹内的顺序连续排列。安装进行中会跳过同步。

| 想做什么 | 操作 |
| --- | --- |
| 创建文件夹 | 长按 App →「移至文件夹」→「新建文件夹」，输入名称 |
| 加入已有文件夹 | 长按 App →「移至文件夹」→ 选择目标文件夹 |
| 调整文件夹内顺序 | 长按含有多个 App 的文件夹 →「整理文件夹」，拖动图标调整顺序 |
| 移出一个 App | 打开文件夹，长按 App →「移至文件夹」→「移出文件夹」 |
| 重命名或解散文件夹 | 长按文件夹，选择「重命名文件夹」或「解散文件夹」 |
| 更换 App 名称或图标 | 长按 App →「自定义外观」→「修改名称」或「更换图标」。恢复原样也在同一菜单中操作 |

### 使用侧边栏

进入「LCPlus 设置 → 侧边栏 → 唤出方式」选择手势，然后打开一个 App 试用。

- **液态边框**　从边框向屏幕内侧滑动展开列表。要移动边框，长按约半秒，等它变成冰晶球后拖到目标位置，松手即可贴边。
- **边缘手势**　从选定的屏幕边缘向内滑动。起滑位置决定列表的展开高度。

轻点列表中的 App 即可切换。单任务模式下可调整缩放、旋转或进入画中画，多任务模式下可切换或关闭运行中的窗口。具体操作取决于 LC 版本和运行模式。

### 安装和更新 App

- **从应用源安装**　先在 LC 中配置兼容 AltStore 或 SideStore 的应用源。点网格右下角上方的按钮，进入「应用源与更新」，点应用名称查看详情、版本和更新说明，再点安装或更新。
- **从文件安装**　在 iOS「文件」中选中 IPA，点「分享」并选择 LiveContainer。LCPlus 读取到安装进度后，会在网格图标上显示进度圆环。
- **保留旧版并另装副本**　在安装前打开「LCPlus 设置 → 应用与显示 → 安装为新 App」。该选项默认关闭，只有一个同包应用时优先覆盖。**仍需在 LC 弹窗中确认安装方式**，已有多个副本时请核对目标。

### 备份与恢复

在「LCPlus 设置 → 数据管理」中操作。备份包含网格布局、文件夹、侧边栏屏蔽名单、自定义名称和图标。**应用安装包和应用内数据需要另行备份。**

1. 点「备份 LCPlus 设置」，将备份保存到「文件」。
2. 换设备时，先在 LC 中恢复应用并安装 LCPlus，再点「恢复 LCPlus 设置」，选择之前保存的文件。
3. 如需重置插件，先导出备份，再点「清除设置与缓存」。此操作会重置 LCPlus 设置。

## 常见问题

**升级后只有 LC 原生网格，找不到插件设置？**

LC 3.8.18 自带网格。请检查 `LCPlus.dylib` 是否直接位于 `Tweaks/UIAddOns/`，确认「插件管理」中的总开关和 LCPlus 开关均已开启，再完全退出并重启 LC。

**点击液态边框没有反应？**

从边框向屏幕内侧滑动即可展开。长按用于调整位置。

**右上角的布局按钮打开了 LC 原生编辑界面？**

轻点右下角的九宫格按钮回到 LCPlus 网格，再点右上角布局按钮。

## 实现与上游仓库

LCPlus 使用 Objective-C 和 UIKit 实现，将应用网格、侧边栏和应用源管理编译为一个 `LCPlus.dylib`，无需修改应用 IPA。

- 侧边栏基于 [oilycn/LCSwitcher](https://github.com/oilycn/LCSwitcher)，原代码采用 [MIT 许可](LICENSE)。
- 应用网格源自 [Kan9e/LCGridLayout](https://github.com/Kan9e/LCGridLayout)，基于 [vaeann 维护的分支](https://github.com/vaeann/LCGridLayout) 继续开发。
- 宿主项目为 [LiveContainer/LiveContainer](https://github.com/LiveContainer/LiveContainer)。

2026 年 12 月 15 日至 22 日，LCPlus 将 LCGridLayout 0.0.6 与侧边栏合并，调整了网格排序、文件夹交互和图标缓存，加入应用源管理与安装进度显示。合并版本按 [GNU AGPL-3.0](Grid/LICENSE-AGPL-3.0) 分发。分发插件时请一并提供对应源码、构建脚本和许可声明。
