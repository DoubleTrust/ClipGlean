# 来贴 · ClipGlean

常驻菜单栏的 macOS 应用。复制过的纯文本、图片和 Finder 文件可以在底部面板中找回。项目以 macOS 13 为最低部署版本，使用 AppKit、SwiftUI 和 ServiceManagement，无第三方依赖。

## 安装

支持 macOS 13 及更新版本，包括 Apple 芯片和 Intel Mac。

1. 下载最新的 `ClipGlean.dmg`。[下载 macOS 安装包](https://github.com/DoubleTrust/ClipGlean/releases/latest/download/ClipGlean.dmg)
2. 打开 DMG，把 `ClipGlean.app` 拖到窗口里的「应用程序」文件夹。升级时请先退出正在运行的旧版。
3. 从「应用程序」打开「来贴」。

安装包使用临时签名。若 macOS 首次打开时拦截，确认下载来源后，可在「系统设置」的「隐私与安全性」中选择「仍要打开」。[Apple 官方说明](https://support.apple.com/zh-cn/102445)

## 使用

1. 打开应用，在菜单栏找到剪贴板图标。macOS 询问粘贴板访问权限时，选择允许。
2. 复制内容后，应用会在记录保存成功时播放一声轻柔的单页翻书声。
3. 在目标应用中点好输入位置，按 `⌘⇧V` 打开历史面板。首次使用时点击「开启自动粘贴…」，在「系统设置 → 隐私与安全性 → 辅助功能」中允许来贴（ClipGlean），再回到目标应用打开面板。
4. 用左右方向键浏览，或输入文字、文件名和路径片段搜索。多个关键词用空格分隔，搜索时按上下方向键浏览。点击卡片或按回车，来贴会向原应用发送 `⌘V`。选中的内容也会作为一条新记录出现在最左侧。未授权时，选中内容后可在目标位置按 `⌘V` 手动粘贴。
5. 在菜单栏点击剪贴板图标，选「设置…」，可修改快捷键、开启登录时启动，以及选择保留 3 天、7 天或 14 天。默认保留 7 天。

文本和图片保存在本机。文件卡片显示原始路径，长路径和多文件列表可在卡片内滚动查看。粘贴时需要原文件仍在该路径。多选文件会作为同一组找回。应用在启动和运行期间按复制时间清理过期记录。缩短保留期限时，会立即清理已超期的记录。

## 更新

在菜单栏打开「设置…」，在「软件更新」里查看当前版本并点击「检查更新」。发现新版后，点击「下载并更新」，应用会从 GitHub Releases 下载安装包，校验后安装并重新打开。

## 从源码构建

建议使用 Xcode 26 或更新版本。首次编译前请打开 Xcode 完成初始设置。

```sh
git clone https://github.com/DoubleTrust/ClipGlean.git
cd ClipGlean
xcodebuild -project ClipboardHistory.xcodeproj -scheme ClipboardHistory \
  -configuration Release -destination 'generic/platform=macOS' -derivedDataPath build build
open build/Build/Products/Release
```

也可以在 Xcode 中打开 `ClipboardHistory.xcodeproj`，选择 `ClipboardHistory` scheme 和 `My Mac`，按 `⌘R`。

运行新版前请退出仍在运行的旧版，让新版注册全局快捷键。可以在「活动监视器」中找到旧版进程。

## 测试复制历史

在工程根目录运行以下命令。测试使用独立的粘贴板和临时目录，覆盖重复复制、文件与图片顺序、过期清理和存储失败。

```sh
mkdir -p build
swiftc -swift-version 6 Sources/ClipboardData.swift Sources/HistoryController.swift \
  Tests/HistoryControllerTests.swift -o build/history-tests
build/history-tests
```

## 发布新版

更新 `Resources/Info.plist` 中的应用版本。版本变更合入 `main` 后，给对应提交推送与版本一致的标签，例如应用版本为 `1.2` 时推送 `v1.2`。GitHub Actions 会构建并把 `ClipGlean.dmg` 发布到 Releases。

## 音效来源

复制提示音 `Resources/Recorded.wav` 取自 [StarNinjas](https://opengameart.org/users/starninjas) 实录的 [10 Book Page Flips](https://opengameart.org/content/10-book-page-flips)（CC0）。截取 `book_flip.4.ogg` 的 0.116–0.396 秒，保留原始采样率和双声道，调整音量并在首尾做短淡入淡出，以 44.1 kHz、24 位 PCM WAV 保存。
