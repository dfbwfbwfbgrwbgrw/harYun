# README

# 云析 · YunX — HarmonyOS NEXT 版


把 Kotlin 版 [YunX（云析）](https://github.com/CYQawa/YunX) 的**下载内核**移植到 HarmonyOS NEXT（Stage 模型 / ArkTS）。（未完工）核心目标：

1. **后台长时间高速下载**：非托管 Range 分片并发 + 断点续传 + `DATA_TRANSFER` 长时任务保活，切后台/锁屏后持续下载不被冻结、不被省电限速。
2. **实况窗显示**：LiveView Kit 进度胶囊/卡片 + 系统实况通知双通道，状态栏胶囊、通知中心、锁屏实时显示进度与速度。

> 原项目 316 个 Kotlin 文件覆盖了十几个网盘/视频平台的登录与解析。本移植聚焦两条硬性要求（下载引擎 + 后台/实况窗），平台解析层保留统一的 `ShareLinkParser` 与扩展位，直链下载开箱即用。
>
> **1.0beta1 更新**：完成全面漏洞审查与修复（详见 [SECURITY_AUDIT.md](SECURITY_AUDIT.md)），并补齐应用框架层：AbilityStage 应用入口、全局上下文、网络监听、崩溃捕获、重启自动续传、深链接/通知跳转、文件打开预览、设置补全。
>
> **1.0beta2 更新**：第 2 轮深度审查，修复进度重复计数回归、弹性区缺口无法自愈、Content-Range 串片等 9 项漏洞（详见 [SECURITY_AUDIT2.md](SECURITY_AUDIT2.md)），并用 HarmonyOS Kit 新增文件 SHA-256 校验（CryptoArchitectureKit）、下载前空间预检（CoreFileKit statfs）、网络感知抢占门控（NetworkKit）。
>
> **1.0beta3 更新**：第 3 轮（最终）审查，修复带 Range 探测的 OOM 遗漏分支、单流回退截断文件被误标完成等 4 项问题（详见 [SECURITY_AUDIT3.md](SECURITY_AUDIT3.md)），单流路径补齐中断与 SHA-256 能力。

---

## 一、工程结构

```
yunx-harmony/
├── AppScope/app.json5                  # bundleName / 版本 / 图标
├── build-profile.json5                 # SDK 5.0.0(12)
├── entry/src/main/
│   ├── module.json5                    # 权限 + backgroundModes: dataTransfer
│   ├── resources/rawfile/yunx_capsule.png   # 实况窗胶囊图标
│   └── ets/
│       ├── entryability/
│       │   ├── AppAbilityStage.ets     # ★ 应用入口：全局初始化 + 崩溃捕获
│       │   └── EntryAbility.ets        # UIAbility：深链接/分享/通知跳转
│       ├── common/
│       │   ├── GlobalContext.ets       # ★ Application 级上下文（防 context 失效）
│       │   ├── NetworkMonitor.ets      # 网络状态查询与监听（NetworkKit）
│       │   ├── StorageGuard.ets        # ★ 下载前空间预检（CoreFileKit statfs）
│       │   ├── FileHasher.ets          # ★ 文件 SHA-256（CryptoArchitectureKit）
│       │   ├── OpenFileHelper.ets      # 下载完成后系统打开
│       │   ├── EventBus.ets / Logger.ets / Utils.ets
│       ├── model/DownloadTask.ets      # TaskInfo + 状态常量
│       ├── data/
│       │   ├── db/DownloadTaskDao.ets  # RDB 持久化（version=3，含 sha256 迁移）
│       │   ├── prefs/SettingsRepository.ets
│       │   └── network/ShareLinkParser.ets  # 11 平台分享链接识别
│       ├── download/
│       │   ├── DownloadManager.ets     # ★ 任务池 + 弹性区 + 完整性校验内核
│       │   ├── ChunkDownloader.ets     # ★ Range 分片流式下载/HEAD 探测/单流回退
│       │   ├── ElasticAllocator.ets    # 速度自适应 + 尾部收缩
│       │   ├── HttpRangePolicy.ets     # Content-Range 解析校验
│       │   └── BackgroundKeepAlive.ets # ★ DATA_TRANSFER 长时任务（引用计数）
│       ├── liveview/LiveViewController.ets  # ★ 实况窗创建/更新/结束
│       └── pages/                      # 解析 / 下载 / 设置 / 关于
```

## 二·补、漏洞审查与框架补全（1.0beta1）

完整的漏洞发现与修复清单见 [SECURITY_AUDIT.md](SECURITY_AUDIT.md)。关键项：

- **数据安全**：修复「失败分片永久丢失导致缺字节文件被标记完成」——加入单片内重试 + 合并前 `verifyIntegrity()` 逐区间校验 + 合并后长度校验三重闸门。
- **正确性**：修复 `responseCode` 变量遮蔽（曾导致所有分片被误判失败）、进度重复计数、断点续传字节重复累加。
- **OOM**：探测文件大小从整文件 GET 改为 HEAD。
- **健壮性**：慢连接"假死"时抢占轮询、定时器异常路径清理、缓存目录递归删除、文件名路径遍历净化。
- **应用框架**：AbilityStage + Application 上下文 + 网络监听 + 崩溃捕获 + 幂等初始化 + 重启自动续传 + 深链接/通知跳转下载页 + 文件打开 + 设置补全。

## 二·再补、第 2 轮审查与 Kit 优化（1.0beta2）

完整清单见 [SECURITY_AUDIT2.md](SECURITY_AUDIT2.md)。关键项：

- **进度正确性**：用「按分片记账 + 磁盘真值增量校正 (`credit`)」取代裸累加，彻底消除断点续传/抢占重试时的进度重复计数（第 1 轮的修复在此回归，本轮根治）。
- **自愈能力**：弹性区断点恢复改为「连续无缝覆盖末端」，缺口后续块删除重下，缺口可被补齐、任务能自愈。
- **数据完整性**：206 响应校验 `Content-Range` 起点，防止 CDN 串片导致「长度正确但内容错位」的损坏文件。
- **中断可靠性**：暂停/删除时通过 `cancel` 标志在 200ms 内中断在飞请求；删除轮询等待线程退出；限速器改为无竞态的债务模型。
- **Kit 优化**：新增 `FileHasher`（CryptoArchitectureKit，SHA-256 落库并展示）、`StorageGuard`（CoreFileKit statfs，下载前空间预检）、NetworkKit 网络感知抢占门控、系统分享文本直达解析。

## 二·终检、第 3 轮审查与最终修复（1.0beta3）

完整清单见 [SECURITY_AUDIT3.md](SECURITY_AUDIT3.md)。关键项：

- **OOM 遗漏分支**：`probeSize` 带 Range 探测原用「非流式 GET + STRING」，服务器忽略 Range 时会把整文件载入内存；改为流式 GET（收到响应头即解析并销毁）+ HEAD 双路径，绝不缓存响应体。
- **数据完整性**：单流回退的 `dataEnd` 原只要 `written>0` 就判成功，服务器截断响应会把残缺文件标记为完成；改为已知总大小时必须写满才成功。
- **中断可靠性**：单流回退路径新增 200ms 轮询检查取消标志，假死连接也能被暂停/删除中断。
- **落盘健壮性**：单流跨文件系统 `renameSync` 失败时降级为逐块复制；单流完成后与分片路径一致地计算并落库 SHA-256。

## 二、如何构建运行

1. 用 **DevEco Studio 5.0+** 打开本目录（File → Open → 选择 `yunx-harmony`）。
2. 连接 HarmonyOS NEXT 真机（实况窗在模拟器上无效果），登录华为开发者账号签名。
3. 执行 `Run 'entry'`，或用 hvigorw 命令行：
   ```bash
   hvigorw assembleHap --mode module -p product=default -p buildMode=debug
   ```
4. 首次运行后：
   - 在「设置 → 应用和服务 → 应用启动管理」中关闭本应用的自动管理、手动允许**后台活动**（否则长时任务无法保活）。
   - 在「设置 → 应用和元服务 → 云析 → 实况窗」打开开关。
5. 在「解析」页粘贴一个**文件直链**，点「解析」→「开始高速下载」。切到桌面/锁屏即可看到实况窗进度。

## 三、两个硬性要求的实现要点

### 1. 后台长时间高速下载

| Kotlin 原实现 | HarmonyOS NEXT 移植 |
| --- | --- |
| 前台 Service + WAKE\_LOCK 保活 | `backgroundTaskManager.startBackgroundRunning(ctx, ['dataTransfer'], wantAgent)` 长时任务，无时长上限 |
| 通知栏进度（Android 16 流体云） | 长时任务返回的 `notificationId` + 实况窗类型通知持续更新进度（系统要求数据传输类长时任务必须更新进度，否则会被取消） |
| OkHttp Range 分片 + 协程并发 | `http.requestInStream` 流式接收 + Promise 并发 worker 池，边收边写分片文件（64KB 缓冲 + TCP 背压，不囤积整块响应体） |
| `chunkCountFor` 分片规划 | 逐行移植（\<5MB:1 / \<50MB:8 / \<500MB:32 / ≥500MB:64，×8 盈余，512 硬上限） |
| 弹性区 + 尾部收缩 | `ElasticAllocator`：块 ≈ 单路 5 秒下载量（256KB\~4MB），尾部均分给所有连接，消除「最后一点特别慢」 |
| 慢连接抢占 | 1 秒看门狗采样每路瞬时速度，低于 `max(12KB/s, 均速/2)` 且跑够时间就置抢占标志，断旧连接换新连接续传，已写字节不丢 |
| 进度落盘 500ms 节流 | 内存态高频刷新 UI，RDB 低频写库（按时间节流，避免卡顿） |
| 分片合并进度 | 合并阶段单独回调 + 300ms 节流上报，界面不会停在 100% |

**引用计数保活**：多个下载任务共享一条长时任务（`BackgroundKeepAlive.acquire/release`），第一个任务申请、最后一个任务释放，避免并发任务互相取消保活。

### 2. 实况窗

`LiveViewController` 同时维护两条通道：

- **LiveView Kit**（`liveViewManager`）：`event='PROGRESS'`、`subEvent='DOWNLOAD'`，扩展区 `LAYOUT_TYPE_PROGRESS`（百分比进度条），胶囊 `CAPSULE_TYPE_PROGRESS`（进度 + 速度副文本）。`sequence` 单调递增保证更新保序，1 秒节流避免触发频控。
- **系统实况通知**：`NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW` + `SlotType.LIVE_VIEW` + `downloadTemplate` + `typeCode=8`（数据传输固定值），用长时任务的 `notificationId` 发布——这是 DATA\_TRANSFER 长时任务要求的进度通知形态。

下载开始 `start()` → 每秒 `update()` → 完成/失败 `stop()`（终态保留后收起）。

## 四、已知边界与注意事项

- **实况窗权益**：`PROGRESS` 场景需在 AppGallery Connect 申请 Live View Kit 权益；未申请时 LiveView Kit 通道会降级（仅保留系统实况通知），下载不受影响。`isLiveViewEnabled()` 返回 false 时同样只走系统通知。
- **API 版本**：`subEvent='DOWNLOAD'` 为 API 26+ 字段；若用较旧 SDK 编译报「无此字段」，删除 `buildView()` 里的 `subEvent` 一行即可（进度胶囊仍可用）。
- **平台解析**：分享链接识别（11 个平台）已移植，但「分享 → 直链」需要对应平台的登录态 Cookie/JWT 与 API 调用，属于原项目 repository 层；本工程提供直链模式与 `ShareLinkParser`，可按原 Kotlin 的 `{平台}ResolveRepository` 继续补齐。
- **限速档位**：设置页提供 0\~100 MB/s 全局令牌桶限速；分片并发数可到 512（迅雷固定 8，避免 CDN 返回 200 整文件导致回退）。
- **保活验证**：用户划掉通知栏的长时任务通知会触发 `continuousTaskCancel`，引擎会把所有在跑任务同步标记为「已暂停」——这是系统规则，不是 bug，可在下载页点「继续」恢复。
- **重启自动续传**：默认开启（设置页可关）。应用被系统回收后，上次的「下载中」任务会归一为「已暂停」，冷启动约 1.5 秒后自动恢复，分片进度按磁盘实际字节续传。
- **文件打开**：下载完成的卡片提供「打开」按钮，调用系统 viewData 能力；无匹配应用时由系统提示。
- **通知/实况窗点击**：点击长时任务通知或实况窗胶囊会直达下载页（通过 wantAgent 携带 `nav=downloads`）。

## 五、tips～

1，反馈邮箱：qwwr_123456@petalmail.com
2,感谢GPL5.3和hy4，让一个高中生体验到开发的乐趣
3，本项目是YunX原项目的复刻，并不与原项目存在从属关系