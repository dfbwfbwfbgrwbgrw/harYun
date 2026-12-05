# SECURITY\_AUDIT

# 云析 HarmonyOS NEXT 版 — 漏洞检查与修复报告

本报告记录对首版实现的全面静态安全/健壮性审查结果，以及本次补全应用框架后的修复情况。

审查日期：2026-12-05
审查范围：`entry/src/main/ets/**` 全部 ArkTS 源码、`module.json5`/`app.json5` 配置。

---

## 一、审查结论摘要

| 类别 | 发现数 | 已修复 | 说明 |
| --- | --- | --- | --- |
| 严重（数据损坏 / OOM） | 4 | 4 | 分片永久丢失、合并无校验、变量遮蔽、探测整文件 OOM |
| 中等（资源泄漏 / 逻辑错误） | 5 | 5 | 定时器泄漏、抢占失效、重复计数、进度占位等 |
| 安全（路径遍历） | 1 | 1 | 文件名未净化 |
| 框架缺失 | 6 | 6 | AbilityStage、全局上下文、网络监听、崩溃捕获、重启续传、深链接/文件打开 |
| 初始化竞态 | 1 | 1 | 引擎 init 可被并发调用 |

---

## 二、严重漏洞（S 级）

### S1. 失败分片永久丢失 → 合并产出损坏文件

- **位置**：`DownloadManager.ets` `runWorker`
- **问题**：worker 领到分片后，若 3 次请求均失败，仅记录日志即跳到下一片；主池游标 `mainIndex` 与弹性区 `allocator.nextStart` 已前进，该区间永远不会再被下载。而 `mergeToFinal` 只拼接"存在"的分片，最终文件缺失一段字节，任务却被标记为 `COMPLETED`。
- **修复**：worker 领到分片后在**单片内循环重试**（每次从磁盘实际长度续传，不丢已写字节），带退避与次数上限；超限的分片记入 `deadKeys`。
- **配套**：新增 `verifyIntegrity()`，合并前逐区间核对分片大小，任何缺口/未下载区间都拒绝完成并抛出失败。

### S2. 合并后不校验最终文件大小

- **位置**：`mergeToFinal`
- **问题**：即使分片齐全，也未验证合并结果长度是否等于 `total`。
- **修复**：累计实际写入字节，结束后不等于 `ctx.total` 则删除残缺文件并抛错（纵深防御）。

### S3. `responseCode` 变量遮蔽导致所有分片被误判失败

- **位置**：`ChunkDownloader.ets` `downloadChunkOnce`
- **问题**：`requestInStream` 回调参数名为 `responseCode`，遮蔽了外层同名变量，回调里 `responseCode = responseCode` 为自赋值，外层永远为 -1。于是 `trySettle` 中 `responseCode === 206` 永不成立，分片被判为失败。
- **修复**：回调参数改名 `code`，显式存回外层变量。

### S4. 探测文件大小时整文件载入内存（OOM）

- **位置**：`ChunkDownloader.probeSize(withRange=false)`
- **问题**：用 `GET` + `expectDataType: ARRAY_BUFFER` 探测，服务器忽略 Range 时会把整个文件下载进内存，大文件必然 OOM。
- **修复**：改用 `HEAD` 请求只读 `Content-Length`。

---

## 三、中等漏洞（M 级）

### M1. 慢连接抢占对"假死"连接失效

- **位置**：`ChunkDownloader.downloadChunkOnce`
- **问题**：抢占标志仅在 `dataReceive` 回调中检查。连接卡住时无数据到达，标志永远不被检查——而这正是最需要抢占的场景。
- **修复**：新增 200ms 独立轮询定时器检查抢占标志，`cleanup()` 中统一清理。

### M2. 看门狗定时器异常路径泄漏

- **位置**：`DownloadManager.runTask`
- **问题**：`watchdogTimer` 仅在 `Promise.all` 正常返回后清理；若 worker 抛异常走 catch，定时器持续每秒触发，对已结束上下文 `emit`/写库。
- **修复**：按任务 id 登记到 `watchdogTimers` Map，`finally` 兜底清理。

### M3. 单流回退定时器泄漏

- **位置**：`DownloadManager.runSingleStream`
- **问题**：`downloadFull` 抛异常时 `clearInterval` 被跳过。
- **修复**：用 `try/finally` 包裹，保证定时清理。

### M4. 进度重复计数

- **位置**：`runWorker` + `resumeFromDisk`
- **问题**：断点续传时 `resumeFromDisk` 已把磁盘字节计入 `baseBytes`，worker 领到已完成分片又累加一次，进度虚高。
- **修复**：分片"已完成"分支只 `continue` 不再累加（字节已在 `resumeFromDisk` 计入）。

### M5. 缓存目录无法清理

- **位置**：`DownloadManager.remove` / plan 变化清空
- **问题**：`fileIo.rmdirSync` 在鸿蒙不支持 `recursive`，非空目录删除失败被吞，分片缓存永久残留。
- **修复**：新增 `deleteDirRecursive`，先遍历 `unlink` 所有文件再删目录。

---

## 四、安全漏洞（路径遍历）

### P1. 文件名未净化导致越权写入

- **位置**：`DownloadManager.guessFileName` / `finalPath`
- **问题**：文件名来自 URL path 或用户在高级选项的输入，未过滤 `../`、`/`、`\`、控制字符。`finalPath` 直接拼接 `${dir}/${fileName}`，可逃逸下载目录写入沙箱其他位置。
- **修复**：新增 `sanitizeFileName`，去除路径分隔符与控制字符、处理全点/尾点；`finalPath` 强制调用并给去重循环加 10000 次上限防死循环。

---

## 五、框架缺失补全

| 缺失项 | 补充实现 |
| --- | --- |
| 应用级入口 | 新增 `AppAbilityStage`（AbilityStage）：保存 Application 上下文、初始化事件总线与网络监听、注册 JS 崩溃/未处理 Promise 捕获 |
| 全局上下文 | 新增 `GlobalContext`：引擎单例改用 Application 级 context，避免 UIAbility 销毁后 context 失效导致后台组件崩溃 |
| 网络状态 | 新增 `NetworkMonitor`：网络连通/WiFi 查询与变化监听 |
| 初始化竞态 | `DownloadManager.initOnce` / `ready()`：幂等初始化，页面操作前 await 就绪 |
| 重启自动续传 | `init()` 中依据 `autoStart` 设置自动恢复 PAUSED 任务 |
| 深链接/分享进入 | `EntryAbility.handleIncomingWant` 处理 `nav=downloads` 与分享文本；通知/实况窗点击 wantAgent 带 `nav` 参数直达下载页 |
| 文件打开 | 新增 `OpenFileHelper`，下载完成项提供"打开"按钮，用系统 viewData 能力打开 |
| 设置补全 | 自动续传开关、下载目录自定义并落盘 |
| 实况窗开关接入 | `LiveViewController` 尊重应用内 `liveView` 设置（双开关） |
| 长时任务取消同步 | `cancelCallback` 同步将任务状态置 PAUSED 并落盘，修复 UI 假"下载中" |
| DB 版本 | `StoreConfig.version` 提升为 2，为后续迁移预留 |

---

## 六、静态校验结果

- 23 个 ArkTS 源文件括号/结构平衡：全部通过
- 所有相对 `import` 目标文件存在：全部通过
- 所有 JSON5 配置可解析：全部通过
- 新增导出符号（如 `EventBus.NAV_TO_DOWNLOADS`）引用一致：通过

> 说明：本工程需在 DevEco Studio 5.0+ 中做最终编译验证。部分 HarmonyOS API 字段（如 `NetworkMonitor` 中的 `NetBearType`、`OpenFileHelper` 中的 `FLAG_AUTH_READ_URI_PERMISSION`）已按官方公开 API 命名编写，若目标 SDK 版本字段名存在差异，按编译提示微调即可；相关逻辑均已 `try/catch` 兜底，不影响下载主流程。
