# 来贴 · ClipGlean

常驻菜单栏的 macOS 应用。复制过的纯文本、图片和 Finder 文件可以在底部面板中找回。项目以 macOS 13 为最低部署版本，使用 AppKit、SwiftUI 和 ServiceManagement，无第三方依赖。

## 安装

运行需要 macOS 13 或更新版本。编译需要 Xcode 16.3 或更新版本，首次编译前请打开 Xcode 完成初始设置。

1. 在终端克隆源码并构建应用。

   ```sh
   git clone https://github.com/DoubleTrust/mac-clipboard-history.git
   cd mac-clipboard-history
   xcodebuild -project ClipboardHistory.xcodeproj -scheme ClipboardHistory \
     -configuration Release -destination 'generic/platform=macOS' -derivedDataPath build build
   open build/Build/Products/Release
   ```

2. 退出仍在运行的旧版应用。把 Finder 中的 `ClipGlean.app` 拖到「应用程序」文件夹，出现替换提示时选择替换。
3. 从「应用程序」打开「来贴」。

## 使用

1. 打开应用，在菜单栏找到剪贴板图标。macOS 询问粘贴板访问权限时，选择允许。
2. 复制内容后，应用会在记录保存成功时播放一声提示音。
3. 按 `⌘⇧V` 打开屏幕底部的历史面板，面板会铺到当前屏幕两侧。用左右方向键浏览，按回车或点击卡片取回内容，再按 `⌘V` 粘贴。
4. 在菜单栏点击剪贴板图标，选「设置…」，可修改快捷键、开启登录时启动，以及选择保留 3 天、7 天或 14 天。默认保留 7 天。

文本和图片保存在本机。文件卡片显示原始路径，长路径和多文件列表可在卡片内滚动查看。粘贴时需要原文件仍在该路径。多选文件会作为同一组找回。应用在启动和运行期间按复制时间清理过期记录。缩短保留期限时，会立即清理已超期的记录。

## 编译

在 Xcode 中打开 `ClipboardHistory.xcodeproj`，选择 `ClipboardHistory` scheme 和 `My Mac`，按 `⌘R`。本机编译使用临时签名。

运行新版前请退出仍在运行的旧版，让新版注册全局快捷键。可以在「活动监视器」中找到旧版进程。
