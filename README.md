# [LCPlus](https://github.com/igarashikenshin/LCPlus)

LCPlus 是一款面向 LiveContainer 3.8.0 及以上版本的 iOS 插件。它将应用列表显示为可分页的图标网格，并提供侧边栏，让你在运行应用时直接切换窗口、调整缩放或进入画中画。

## 项目截图

<p align="center">
  <a href="docs/screenshots/grid-light.webp"><img src="docs/screenshots/grid-light.webp" width="32%" alt="应用网格（浅色）"></a>
  <a href="docs/screenshots/folder-light.webp"><img src="docs/screenshots/folder-light.webp" width="32%" alt="文件夹（浅色）"></a>
  <a href="docs/screenshots/layout.webp"><img src="docs/screenshots/layout.webp" width="32%" alt="自订布局"></a>
</p>
<p align="center">
  <a href="docs/screenshots/grid-dark.webp"><img src="docs/screenshots/grid-dark.webp" width="32%" alt="应用网格（深色）"></a>
  <a href="docs/screenshots/folder-dark.webp"><img src="docs/screenshots/folder-dark.webp" width="32%" alt="文件夹（深色）"></a>
  <a href="docs/screenshots/menu.webp"><img src="docs/screenshots/menu.webp" width="32%" alt="应用长按菜单"></a>
</p>
<p align="center">
  <a href="docs/screenshots/sources.webp"><img src="docs/screenshots/sources.webp" width="32%" alt="应用源与更新"></a>
  <a href="docs/screenshots/detail.webp"><img src="docs/screenshots/detail.webp" width="32%" alt="应用详情"></a>
</p>
<p align="center">
  <a href="docs/screenshots/settings-light.webp"><img src="docs/screenshots/settings-light.webp" width="32%" alt="边缘手势设置"></a>
  <a href="docs/screenshots/settings-dark.webp"><img src="docs/screenshots/settings-dark.webp" width="32%" alt="液态边框设置"></a>
</p>

## 应用网格

- **排序与整理**　选择 LiveContainer 的排序规则时，网格跟随原生顺序。选择「自订」后，可以拖动应用和文件夹，停在屏幕边缘即可跨页移动。切换排序方式会保留自订布局。
- **文件夹**　首页显示前九个应用的缩略图。轻点文件夹从图标位置展开，左右滑动翻页，轻点面板外部收起。
- **外观**　支持四列或五列布局、图标大小、应用名称、顶部间距、深浅色模式和自定义背景。长按应用可修改名称和图标。
- **应用源与更新**　读取 LiveContainer 中配置的 AltStore 和 SideStore 兼容源。点击右下角的更新按钮可查看版本、更新说明和应用详情，再选择安装或更新。外部分享 IPA 时，网格会在能读取宿主进度的情况下显示安装进度。

## 侧边栏

轻点液态边框或向内滑动即可展开列表。长按半秒后，边框变为可拖动的冰晶球，松手后吸附到最近的屏幕边缘。也可以选择边缘手势，列表会尽量以起滑位置为中心展开。

单任务模式支持快速切换应用、缩放、旋转和画中画。多任务模式可以切换或关闭运行中的窗口。可用操作取决于 LiveContainer 版本及当前运行模式。

## 实现与上游仓库

LCPlus 使用 Objective-C 和 UIKit 实现，将应用网格、侧边栏和应用源管理编译为一个 `LCPlus.dylib`，无需修改应用 IPA。

- 侧边栏基于 [oilycn/LCSwitcher](https://github.com/oilycn/LCSwitcher)，原代码采用 [MIT 许可](LICENSE)。
- 应用网格源自 [Kan9e/LCGridLayout](https://github.com/Kan9e/LCGridLayout)，基于 [vaeann 维护的分支](https://github.com/vaeann/LCGridLayout) 继续开发。
- 宿主项目为 [LiveContainer/LiveContainer](https://github.com/LiveContainer/LiveContainer)。

2026 年 12 月 15 日至 22 日，LCPlus 将 LCGridLayout 0.0.6 与侧边栏合并，调整了网格排序、文件夹交互和图标缓存，加入应用源管理与安装进度显示。合并版本按 [GNU AGPL-3.0](Grid/LICENSE-AGPL-3.0) 分发。分发插件时请一并提供对应源码、构建脚本和许可声明。
