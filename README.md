# MuseDock · iOS 14+ Muse 单 App 多账号

在**一个 App**里切换 10 个 Muse 账号：基于 [Reynard Browser](https://github.com/minh-ton/reynard-browser)（Gecko 内核，iOS 13+）重新打包，iOS 14.0+ 可用（TrollStore 安装）。

iOS 14/15/16 自带的 WebKit 太旧，Muse 网页版打不开；而 muse-launcher-ios 依赖 iOS 17 才有的 WKWebsiteDataStore(forIdentifier:)。本方案改用 Reynard 的 Gecko 内核：每个账号有自己独立的 Gecko 数据根目录（Cookie / localStorage / IndexedDB / 历史 / 标签页都在里面），彼此完全隔离。

## 产物（GitHub Releases）

最新版：https://github.com/haha1314521/MuseDock-iOS14/releases/latest

- Muse.ipa — 单 App 多账号版（v3.0.6，基于官方 Reynard 0.26.0 TrollStore 版）
  - 桌面只出现一个 App 图标，名字叫「Muse多账号」
  - 内置 10 个账号槽位，每个槽位的数据目录互相独立
  - App 里右上角有悬浮按钮「账号 N」，点开账号列表，点一下即切换；左滑可重命名
  - 账号名称 / 备注沿用旧版 MuseDock 面板里写过的内容
  - 切换账号后 App 会退出，**重新点桌面图标打开**即进入新账号（iOS 同一 bundle id 不能双开，切换=重启进程）
  - 全局代理（抽屉右上角地球图标）：HTTP / SOCKS5，支持用户名密码、HTTP 代理 TLS 加密连接；必须先点「测试代理」通过后才能保存启用；只对 App 内网页生效，保存后需退出并重新打开
  - 代理通过本机 `127.0.0.1` 回环转发（支持 HTTP CONNECT Basic 认证 / SOCKS5 账号密码 / TLS 到代理 / SOCKS5 远端 DNS），再把 Gecko 的 `network.proxy.*` 指到该本地端口；每个账号的 profile 各自写入 user.js
  - 抽屉卡片显示每个账号的「额度已用 xx%」和登录态绿点：通过改写内置 readerview WebExtension（随 Reynard 自带、启动即安装）注入 `muse.ai` 页面脚本，从用量页/DOM/Next.js server-action 响应里抓 `percentUsed`，再经本机控制端口（45789-45798）回传 native 缓存；登录态检查 `hatch_sess` cookie。首次需打开该账号的用量页后才会显示/自动刷新
  - v2.3.0 隐藏 Reynard 工具栏/地址栏/标签栏并把网页铺满全屏（dylib 运行时移除 BrowserChrome、把 Toolbar 高度清零并让 ContentView 约束到全屏；网页内滑动返回仍可用）
  - v2.4.0 前进/刷新快捷手势：双指轻点刷新、双指右滑前进、双指左滑后退（键盘弹出时不触发；触发后顶部短暂提示 + 轻触觉反馈）
  - v2.5.0 首次进入默认只有账号 1，自动打开 https://muse.ai/（未登录自然进入登录页）；底部「新增账号」创建独立环境并切换（最多 10 个）
  - v3.0.0 仿照 MuseLauncher 重做界面和功能：顶部悬浮胶囊账号栏（圆形头像 + 额度进度环 + 当前/在线状态 + 新增 + 设置）；编辑账号页（相册头像 / 名称 / 头像环颜色 / 删除）；设置页（外观模式、账号列表、代理配置、清缓存，账号左滑清缓存/删除）；页面注入登录「继续」按钮修复、长按选字/屏蔽网页自定义菜单
  - v3.0.1 首次打开账号直接调用 Reynard 新建标签（customURL → https://muse.ai/），不再依赖 reynard:// 链接，修复首开黑屏和跳到官方 Reynard 浏览器的问题
  - v3.0.2 新增/切换账号、保存代理、清理缓存后调用系统拉起自身自动重新打开 App
  - v3.0.3 自动重开改由派生一个短命子进程在主进程退出后拉起自身；首次进入账号以真实页面心跳确认，未加载则新建标签重试，修复新账号（账号 2）手动打开仍黑屏/不进入登录页
  - v3.0.4 首次进入显示「正在加载 Muse」加载页，页面就绪后淡出；9 秒未加载显示「重新加载」按钮
  - v3.0.5 修复登录页无法聚焦/键盘不弹出：主浏览器窗口保持 key window；设置/编辑弹窗期间才让悬浮窗口成为 key window
  - v3.0.6 自动重开改用 App 内独立签名小助手 `muse-relaunch-helper`：主进程退出后由助手调用 SpringBoardServices / LSApplicationWorkspace 拉起 App

旧版 v1.0.0（面板 + 10 个独立分身 Muse1.tipa~Muse10.tipa）仍可在旧 Release 下载；安装 v2 后旧的 Muse1~10 可以自行卸载。

## 安装

1. 用 **TrollStore** 安装 Muse.ipa（可直接覆盖旧版 MuseDock 面板，bundle id 相同）。
2. 打开「Muse多账号」；右上角「账号 N」→ 选一个账号 → 「退出并切换」→ 重新点桌面图标。
3. 在 Muse 页面登录该账号；下次切回这个账号会保留登录态。

> 未在真机 iOS 14 上实测。账号切换依赖 Reynard/Gecko 对 MOZ_APP_DATA / MOZ_LOCAL_APP_DATA 的支持（与 Reynard 越狱版 iOS 13 使用同一机制）。

## 构建

GitHub Actions .github/workflows/build.yml（macos-15-intel）自动：

1. 下载 Reynard 官方 Reynard-TrollStore.tipa；
2. 编译 libMuseDock.dylib（tools/muse_dock.m）：读取当前槽位（musedock.activeSlot），为每个槽位设置独立的 MOZ_APP_DATA / MOZ_LOCAL_APP_DATA，并把 Application Support/AppData 软链到该槽位目录；用 UIKit 在右上角加悬浮「账号 N」按钮和账号选择面板；
3. tools/build_app.py 改 bundle id（com.haha1314521.musedock）/显示名/版本、注入 dylib、ldid 重签，输出 dist/Muse.ipa；
4. 发布到 GitHub Release。

## 许可 / 致谢

- 基于 [minh-ton/reynard-browser](https://github.com/minh-ton/reynard-browser)（GPLv3；Gecko patches MPL 2.0）。
- 多账号概念参考 [seekstars306/muse-launcher-ios](https://github.com/seekstars306/muse-launcher-ios)（MIT）。本仓库不包含其代码。
- 单 App 账号切换层（libMuseDock.dylib）为本仓库原创代码。
