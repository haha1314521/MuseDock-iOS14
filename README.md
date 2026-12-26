# MuseDock · iOS 14+ Muse 单 App 多账号

在**一个 App**里切换多个 Muse 账号：基于 [Reynard Browser](https://github.com/minh-ton/reynard-browser)（Gecko 内核，iOS 13+）重新打包，iOS 14.0+ 可用（TrollStore 安装）。

iOS 14/15/16 自带 WebKit 太旧，Muse 网页版无法正常使用；而依赖 iOS 17 `WKWebsiteDataStore(forIdentifier:)` 的方案也不兼容。MuseDock 改用 Reynard 的 Gecko 内核：每个账号拥有独立的 Gecko 数据根目录（Cookie / localStorage / IndexedDB / 历史 / 标签页），彼此隔离，并通过一个原生 dylib 提供账号切换、悬浮账号栏、代理、额度/资料读取等界面。

## 最新版本

- Release：https://github.com/haha1314521/MuseDock-iOS14/releases/tag/v3.4.5
- 安装包：`Muse.ipa`（约 92 MB，bundle id `com.haha1314521.musedock`，可直接覆盖旧版安装，账号数据保留）

## 功能

- **单 App 多账号**：安装后桌面只有一个「Muse」图标；默认只有账号 1，可在设置中新增（最多 10 个），每个账号独立 Cookie / 登录态 / 缓存 / 标签页。
- **左上角悬浮球**：
  - 默认显示当前账号剩余额度百分比与进度环（有额度数据时），也可拖动到屏幕任意位置（含顶部）；
  - 点击展开紧凑账号栏：当前账号胶囊（头像 + 名称 + 「剩 X%」）、其他账号头像环、在线绿点、＋新增账号、右侧设置按钮；
  - 点其他账号即切换，切换/新增账号后通过内置签名助手自动重新拉起 App；点外部或 10 秒自动收起。
- **账号编辑**：支持名称、相册头像（自动裁成方形）、头像环颜色、删除账号；未手动设置时优先展示自动读取的 Muse 角色名称/头像。
- **额度自动显示/更新（v3.2.3 回滚）**：
  - v3.2.2 的 manifest `world: "MAIN"` 注入导致页面加载不出/后台反复启动，已整体回滚到稳定的 v3.2.1 readerview 注入方案；先保证 App 正常打开（自动发现逻辑保留但待在稳定的 MAIN 注入方案下启用）；
  - **自动发现额度请求**：读取已登录页 HTML 中的 Next.js chunks，定位设置模块并找到 `fetchSubscriptionAction` 的 action ID，直接以同源 `POST /`（`[{includeAgreement:true}]`）获取 `percentUsed`；使用 `force-cache` 复用已加载 chunk，账号2无需先打开设置页；
  - 同时持续拦截同源 server action 与 `/api/*` 响应作为兜底；学到的 action/body 写入原生全局并**跨账号共享**，之后每 60 秒及回到前台时自动刷新；
  - 若自动发现失败，页面会在 5.5s 尝试打开一次 Muse 设置/用量入口，学到后自动关闭；也可手动进入一次用量页触发。
- **Muse 角色资料（v3.2.0）**：页面探针拦截 `/api/*` 响应与内嵌 RSC 中的 `muse_profile` / `profile_picture_url`，原生自动下载角色头像并按当前账号缓存，名称与头像自动更新到悬浮栏/账号栏。
- **全局代理**：HTTP / SOCKS5，支持用户名密码、HTTP 代理 TLS 加密；保存前必须测试通过；本机 `127.0.0.1` 回环转发出上游，每个账号 profile 自动写入 Gecko 代理配置；保存后自动重启生效。
- **浏览器界面**：隐藏 Reynard 工具栏/地址栏/标签栏，网页铺满全屏；保留网页内滑动返回、前进/后退。
- **快捷手势**：双指轻点刷新、双指右滑前进、双指左滑后退（不干扰键盘输入，触发有轻提示）。
- **登录页修复**：解除 Muse 登录页「继续/Continue」按钮在已输入内容时被禁用的问题，支持手机验证码登录。
- **长按选字**：支持长按选择/复制网页文字，屏蔽网页自带长按菜单干扰。
- **外观模式**：跟随系统 / 浅色 / 深色，网页与加载页同步适配。
- **缓存管理**：按账号清缓存、全部清理；设置页提供「诊断日志（重开/额度）」入口。
- **精简安装包**：裁剪 Gecko 非必要资源并 strip XUL 调试符号，IPA 由约 111 MB 降至约 92 MB。

## 安装与使用

1. 用 **TrollStore** 安装 `Muse.ipa`（覆盖安装旧版即可保留账号槽位/配置）。
2. 打开「Muse」，等待加载 `https://muse.ai/`；未登录会进入登录页。
3. 点左上角悬浮球展开账号栏：
   - 点不同头像切换账号（会自动重启 App 进入所选账号）；
   - 点右侧齿轮进入设置（账号管理/新增/删除、外观、代理、缓存、诊断）。
4. 在新账号里登录 Muse；之后切回该账号会保留登录态与缓存。
5. 如需代理：设置 → 代理配置 → 填写并测试通过后保存，App 会自动重启生效。

> 说明：账号切换依赖 Reynard/Gecko 对 `MOZ_APP_DATA` / `MOZ_LOCAL_APP_DATA` 的支持；自动重开依赖 App 包内独立签名的 `muse-relaunch-helper` 与 SpringBoard 拉起权限。

## 版本要点

- **v3.4.5**：媒体选择器/相机期间隐藏悬浮窗，修复拍照确认页仍黑。
- **v3.4.4**：修复拍照确认页预览纯黑（悬浮窗非不透明导致盖住相机预览层），保留代理冲突弹窗。
- **v3.4.3**：加载超过 12 秒弹窗提示手机全局代理与 MuseDock 内置代理冲突；修复「重新加载」不生效。
- **v3.4.2**：含删除清理加固+诊断日志，版本号修正为 3.4.2/build52（v3.4.1 误带 3.4.0/50）。
- **v3.4.1**：删除账号清理加固：sweep 全部 `musedock.*.<slot>` 键、删除残留 slot 目录（失败重试并记日志）、清理指向被删槽的 AppData 软链与 legacy-AppData-<slot>。
- **v3.4.0**：增加 background/content 启动诊断日志（diag: bg ready / diag: content start host）定位新账号一直加载问题。
- **v3.3.9**：修复删除后复用账号槽 ID（删账号5再新增5）首页加载不出：删除/新增复用 ID 时清空全部 per-slot UserDefaults 与残留目录，并迁移旧版残留 pageOpened/autoName/autoAvatarURL。
- **v3.3.8**：切号启动热路径减 IO：repair 版本已 >=4 的槽位直接跳过 cookies/extensions/profile 检查；user.js 内容未变不重写；helper 等待 5ms→1ms。
- **v3.3.7**：切换/新增确认后立即重开（去 0.05s 延时），首开新标签触发与加载层心跳/淡出再收紧，约省 0.2～0.35s。
- **v3.3.6**：桌面名称改为「Muse」（去掉“多账号”）；切换/新增确认后重开等待 0.25s→0.05s。
- **v3.3.5**：新账号首开减负：安全地写入 user.js 启动 prefs（关闭 SafeBrowsing 远程更新/遥测/扩展更新/captive portal/prefetch），不复制扩展或缓存；首登仍是无缓存冷启动。
- **v3.3.4**：修复重置 slot 后因未清 pageOpened 标记/旧 AppData 导致仍不打开 Muse 标签、一直加载；重置时一并清理并强制重新触发首开。
- **v3.3.3**：新账号/损坏 profile 自检修复：未登录且扩展状态不健康、曾打开的旧版槽位自动备份旧 profile 后重建空白环境；已登录但扩展状态损坏则从健康槽位恢复并改写路径；健康已登录账号不动。
- **v3.3.2**：回滚不安全的跨账号 profile 预热（保留已打开的账号不动），把未打开槽位旧 profile 移到备份并重建空白环境；聊天保存图片进相册保留。
- **v3.3.1**：修复新账号一直加载不进首页：不再复制 extensions/extensions.json 等扩展状态（改由新 profile 自行安装内置 readerview 扩展），并自动清理旧版预热残留的跨账号扩展路径；仅保留 prefs/xulstore/times/compatibility 等安全预热文件。
- **v3.3.0**：新账号登录页再提速：已有/新建账号都会补充可复用的 profile 启动文件（含 addonStartup/times/compatibility 与 local startupCache；不复制 cache2），诊断日志增加预热耗时与触发新标签时间。
- **v3.2.9**：网页/聊天记录里点图片「保存」时自动把本次下载的图片写入系统相册（PhotoKit，原文件同时保留在 App 下载目录），悬浮窗提示「已保存到相册」。
- **v3.2.8**：修复相机拍照后本地预览黑图/黑屏（发送到 Muse 仍正常）：对相机返回的 UIImage 用 Standard sRGB 8-bit 重新渲染并烘焙 EXIF 方向后再交给 FilePicker 编码，强制走标准 JPEG 路径；相册/文件上传不受影响。
- **v3.2.7**：新增账号首次进入登录页提速：新槽位首次启动时，从已初始化账号的 Gecko profile 复制可复用的非凭据文件（prefs/扩展元数据/startupCache 等），避开新账号重复做 profile 初始化与启动缓存编译；Cookie、storage、历史、会话与 cache2 均不复制，账号仍完全隔离。
- **v3.2.6**：继续压缩切号启动：重开助手旧进程等待/退出等待与 SBS 后等待均缩短，加载层心跳检测 100ms、淡出 150ms。
- **v3.2.5**：修复设置页滚到底部后额度/缓存自动刷新把列表拉回顶部；改为就地更新可见单元格，不再整表 `reloadData`。
- **v3.2.4**：修复切号时重开助手 PID 探测失效导致重复拉起/反复激活（`page ready after 19.10s`），现在信任 SBS 启动结果只拉起一次，切号加载恢复到约 2～3 秒。
- **v3.2.3**：回滚 v3.2.2 导致无法加载的 manifest MAIN world 注入，恢复稳定打开。
- **v3.2.2**：尝试 MAIN world 清单注入（因加载故障已回滚）。
- **v3.2.1**：从页面 chunks 自动发现 `fetchSubscriptionAction`，修复账号2不显示额度；修复设置页刷新时滚动跳回顶部；重开与启动轮询进一步缩短；诊断日志包含重开/额度事件。
- **v3.2.0**：页面世界 fetch 探针自动抓取/刷新额度；跨账号共享 usage server action；自动读取 Muse 角色名称/头像；自动重开与首次加载提速。
- **v3.1.x**：可拖动悬浮球与展开账号栏、浅色加载页、Muse 官方毛绒头像 App 图标、精简 IPA、登录 403 修复、角色资料读取尝试。
- **v3.0.x**：界面重构为悬浮账号栏 + 设置/编辑页；修复登录输入、首开黑屏、自动重开助手；全屏与手势；图标/加载页。
- **v2.x**：多账号独立 profile、全局代理与本地中转、额度/在线状态、前进/刷新手势、抽屉与账号编辑。

完整历史说明见 GitHub Releases 页面。

## 构建

GitHub Actions（`.github/workflows/build.yml`，macos-15-intel）自动完成：

1. 下载官方 Reynard 0.26.0 TrollStore 包；
2. 编译 `libMuseDock.dylib`（`tools/muse_dock.m`、`muse_proxy.m`、`muse_usage.m`、`muse_fullscreen.m`、`muse_gestures.m`，链接 UIKit / Foundation / Security / CoreGraphics / QuartzCore）与独立签名助手 `muse-relaunch-helper`；
3. `tools/build_app.py` 注入 dylib、改写 readerview 内置扩展（`musedock-content.js` / `musedock-background.js`）、写入图标与版本、ldid 重签并输出 `dist/Muse.ipa`；
4. 发布到 GitHub Release。

本地仅修改扩展脚本时可直接更新 `tools/extension/*.js`；改动原生代码需推送到 GitHub 由 Actions 构建。

## 许可 / 致谢

- 基于 [minh-ton/reynard-browser](https://github.com/minh-ton/reynard-browser)（GPLv3；Gecko patches MPL 2.0）。
- 多账号概念参考 [seekstars306/muse-launcher-ios](https://github.com/seekstars306/muse-launcher-ios)（MIT），本仓库不包含其代码。
- 单 App 账号切换层（`libMuseDock.dylib`）、扩展探针与打包脚本为本仓库原创代码。
