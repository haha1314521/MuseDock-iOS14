# MuseDock · iOS 14+ Muse 多账号

把 **Muse 多账号**带到 iOS 14：管理面板（SwiftUI，iOS 14.0+）+ 10 个基于 [Reynard Browser](https://github.com/minh-ton/reynard-browser)（Gecko 内核，iOS 13+）的独立 Muse 分身。

iOS 14/15/16 自带的 WebKit 太旧，Muse 网页版打不开；而 `muse-launcher-ios` 依赖 iOS 17 才有的 `WKWebsiteDataStore(forIdentifier:)`。本方案改用 Reynard 的 Gecko 内核，每个分身是独立 bundle id 的 app，所以：

- 真正独立的 Gecko profile / Cookie / localStorage / IndexedDB，互不串号；
- 不依赖 iOS 17 的 WebKit 能力，iOS 14.0+ 可用（TrollStore 安装）；
- 每个分身预置新标签页打开 `https://muse.ai/`，打开即到 Muse 登录页，登录一次后下次直接恢复。

## 产物（GitHub Releases）

下载地址：https://github.com/haha1314521/MuseDock-iOS14/releases/tag/v1.0.0


- `MuseDock.ipa` — 多账号管理面板（槽位改名/备注、点「打开」跳转到对应分身）
- `Muse1.tipa` ~ `Muse10.tipa` — 10 个互相隔离的 Muse 分身（基于官方 Reynard 0.26.0 TrollStore 版，已改 bundle id、独立 URL scheme `musedockN`、注入 `libMuseDefaults.dylib` 并 ldid 重签）

## 安装

1. 用 **TrollStore**（推荐）/ AltStore / 爱思助手 安装需要的 `MuseN.tipa`（用几个装几个）。
2. 安装 `MuseDock.ipa`。
3. 打开 MuseDock，给槽位改名字，点「打开」进入对应分身；首次登录 Muse 账号即可。

> 只在 iOS 14+ 的 TrollStore 方案下验证设计；Reynard 官方说明支持 iOS 13+。
> `MuseN.tipa` 是 Reynard 的重新打包副本，所以每个约 110 MB。

## 构建

GitHub Actions `.github/workflows/build.yml`（`macos-15`）自动：

1. `xcodegen` 生成工程并编译 `MuseDock`（deployment target 14.0）；
2. 下载 Reynard 官方 `Reynard-TrollStore.tipa`；
3. 编译 `libMuseDefaults.dylib`（用 `NSUserDefaults` 把 Reynard 的启动项设为 Last Tab + 自定义新标签页 `https://muse.ai/`）；
4. `tools/build_clones.py` 注入 dylib、改 Info.plist/扩展 bundle id/URL scheme、ldid 重签；
5. 发布到 GitHub Release。

## 许可 / 致谢

- 分身基于 [minh-ton/reynard-browser](https://github.com/minh-ton/reynard-browser)（GPLv3；Gecko patches MPL 2.0）。
- 多账号概念参考 [seekstars306/muse-launcher-ios](https://github.com/seekstars306/muse-launcher-ios)（MIT）。本仓库不包含其代码。
- 管理面板为本仓库原创代码。
