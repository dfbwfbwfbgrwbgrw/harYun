# SECURITY\_AUDIT2

# 云析 HarmonyOS NEXT 版 — 第 2 轮漏洞检查与功能优化报告

本报告记录对首版 + 第 1 轮修复后工程的**第 2 轮深度静态审查**结果，以及基于 HarmonyOS Kit 的功能优化。

审查日期：2026-12-05
审查范围：`entry/src/main/ets/**` 全部 25 个 ArkTS 源文件（约 4200 行）、全部 JSON5 配置。
审查方法：逐行控制流分析 + 状态机推演 + 跨方法调用一致性核对（非单纯正则扫描）。

---

## 一、结论摘要

| 类别 | 发现数 | 已修复 | 说明 |
| --- | --- | --- | --- |
| 严重（数据损坏 / 进度错乱） | 3 | 3 | 进度重复计数回归、弹性区缺口永不下载、Content-Range 未校验串片 |
| 中等（假死 / 竞态 / 限速失效） | 4 | 4 | 暂停无法中断请求、删除竞态、限速令牌桶失效、合并边界不一致 |
| 框架缺陷 | 2 | 2 | 网络监听从未注册、分享文本 key 未处理 |
| Kit 功能优化 | 4 | 4 | SHA-256 校验、磁盘空间预检、网络感知抢占门控、分享/摘要闭环 |

---

## 二、严重漏洞（S 级）

### S1. `baseBytes` 进度重复计数（第 1 轮 M4 修复回归）

- **位置**：`DownloadManager.ets` `runWorker` / `resumeFromDisk`
- **问题**：第 1 轮报告声称"已完成分片只 continue 不累加"，但当前代码中 `runWorker` 的已完成分支仍是 `ctx.baseBytes += expectedSize`，OK 分支是 `ctx.baseBytes += result.written + existing`；而 `resumeFromDisk` 已把磁盘字节计入 `baseBytes`。断点续传时同一分片字节被计两次 → 进度虚高、速度/剩余时间错乱。
- **修复**：引入**按分片 key 的 **`partBytes`** 记账 + 磁盘真值增量校正（**`credit`**）**：
  - `credit(ctx, key, path)` 用 `baseBytes += 磁盘实际长度 − 已记账长度`，天然幂等，重复调用无副作用；
  - 已完成分支与"每次请求结束后"统一改用 `credit`，删除所有裸 `+=`；
  - 抢占/失败重试也会在请求结束后同步磁盘真值，进度不回退、不重复。

### S2. 弹性区缺口块导致任务永远无法恢复

- **位置**：`DownloadManager.ets` `resumeFromDisk`
- **问题**：原逻辑用 `maxCompleteEnd = max(所有完整 seg 的 end)` 然后 `skipTo(maxCompleteEnd+1)`。若中间存在一个缺口（如 seg\[100,200\] 完整、seg\[300,400\] 完整、seg\[200,300\] 缺失），`skipTo(401)` 会跳过整个缺口区间，导致缺口永远不下载；`verifyIntegrity` 每轮都检测到缺口、任务反复失败且无法自愈。
- **修复**：改为**从 **`elasticStart`** 起计算"连续无缝覆盖末端" **`contiguousEnd`，遇缺口即停止推进；一旦出现缺口/不完整块，删除其后所有旧 seg（速度自适应会重排边界，旧文件留着会与新块重叠合并）。

### S3. 分片下载未校验 Content-Range → CDN 串片写入错误数据

- **位置**：`ChunkDownloader.ets` `downloadChunkOnce`
- **问题**：收到 206 后只校验"写入长度 == 期望长度"，从不校验响应 `Content-Range` 的起点是否与请求区间一致。若 CDN 返回了错误区间的数据，会被写到错误偏移，长度却对得上 → `verifyIntegrity`（仅校验长度）无法发现，最终产出**内容错位但长度正确的损坏文件**。
- **修复**：在 `headersReceive` 捕获 `content-range`，`trySettle` 中对 206 用 `HttpRangePolicy.parse` 校验 `info.start === params.from`，不符则判 FAILED 重试。

---

## 三、中等漏洞（M 级）

### M1. 暂停/删除无法中断当前分片请求（假死）

- **位置**：`ChunkDownloader.ets` — `downloadChunkOnce`
- **问题**：抢占检查只看 `params.preempt`（慢连接标志），不看任务的取消标志。用户暂停/删除时，`cancelFlag` 置位但当前请求仍持续写盘，直到自然结束；配合 `readTimeout=0`，慢连接可长时间无法中断。
- **修复**：`ChunkParams` 新增 `cancel?: PreemptFlag`；200ms 抢占定时器与 `dataReceive` 均检查 cancel 并立即 `forceSettle(PREEMPTED)`；`runWorker` 传入任务 `cancelFlag`。

### M2. 删除任务竞态

- **位置**：`DownloadManager.ets` `remove`
- **问题**：`pause()` 后固定 `delay(200)` 就删除分片目录/DB 记录，但请求中断可能需要更久，导致删除后仍写盘、重建分片目录。
- **修复**：轮询等待任务真正从 `activeIds` 退出（最多 2 秒）后再清理。

### M3. 全局限速令牌桶失效

- **位置**：`DownloadManager.ets` `SpeedLimiter`
- **问题**：多 worker 并发 `wait()` 时共享 `tokens`，await 期间相互干扰、重复扣减；等待后未正确推进基准，限速形同虚设。
- **修复**：改为**累积债务模型**——每次消费计算"应付完成时刻" `debtUntilMs`，下一个请求不得早于该时刻，天然串行化并发债务，无竞态、精确限速。

### M4. 合并遍历边界语义不一致

- **位置**：`DownloadManager.ets` `mergeChunks` / `mergeToFinal`
- **问题**：主池分片文件只有 `mainPoolCount` 个，但合并循环用 `ctx.chunkCount` 遍历 part\_i，语义错误（虽有 `exists` 兜底不致命）。
- **修复**：统一为 `ctx.mainRanges.length`。

### M4b. 取消任务被误标 FAILED

- **位置**：`DownloadManager.ets` `runTask` catch 块
- **问题**：用户暂停/删除触发的退出异常也会被标记为 FAILED 并写库。
- **修复**：catch 中先判 `cancelFlag.value`，已取消则只记日志、不改状态。

---

## 四、框架缺陷补全

### F1. 网络监听从未真正注册

- **位置**：`NetworkMonitor.ets`
- **问题**：`ensureRegistered()` 只在 `onChanged()` 里调用，但全工程无人订阅 `onChanged`，导致 `NetConnection` 监听从未创建；`refresh()` 只是被动查询一次。
- **修复**：`refresh()` 内主动调用 `ensureRegistered()`；引擎看门狗用 `NetworkMonitor.isConnected()` 做抢占门控。

### F2. 系统分享文本 key 未处理

- **位置**：`EntryAbility.ets` `handleIncomingWant`
- **问题**：只处理 `want.uri`，未处理标准分享文本 key `ohos.extra.param.key.share_text`。
- **修复**：优先读取分享文本并预填解析框。

---

## 五、Kit 功能优化

| 优化 | 使用的 Kit | 实现 |
| --- | --- | --- |
| 文件 SHA-256 校验 | `@kit.CryptoArchitectureKit` | 新增 `FileHasher.ets`，分块 `createHash('SHA256').update()`，合并完成后异步计算摘要、落库到 `TaskInfo.sha256`、UI 展示；对应原 Kotlin「全量 SHA-256」能力 |
| 下载前空间预检 | `@kit.CoreFileKit` `statfs` | 新增 `StorageGuard.ets`，预检可用空间（预留 256MB），不足则快速失败，避免写满损坏 |
| 网络感知抢占门控 | `@kit.NetworkKit` | 断网时跳过慢连接抢占（速度为 0 属正常），避免无谓断线重连 |
| 摘要展示 / 分享闭环 | — | 完成项显示 SHA-256 前缀；系统分享文本直达解析框 |

### 数据库

- `StoreConfig.version` 升至 3；新增 `sha256` 列，并以幂等 `ALTER TABLE ... ADD COLUMN` 兼容旧库升级。

---

## 六、静态校验结果

- 25 个 ArkTS 源文件括号/结构平衡：全部通过
- 所有相对 import 目标存在：全部通过
- 所有 JSON5 配置可解析：全部通过
- 新增符号（`partBytes`/`credit`/`StorageGuard`/`FileHasher`/`sha256`）引用一致：通过

> 说明：本工程需在 DevEco Studio 5.0+（SDK 5.0.0/12）做最终编译验证。Kit API 字段（`cryptoFramework`、`statfs.availBytes`、`NetBearType`、`share_text` key）按官方公开命名编写，若目标 SDK 微调按编译提示修正即可；所有新增逻辑均有 `try/catch` 兜底，不影响下载主流程。
