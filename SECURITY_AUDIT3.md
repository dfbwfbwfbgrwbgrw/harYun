# SECURITY\_AUDIT3

# 云析 HarmonyOS NEXT 版 — 第 3 轮（最终）漏洞检查报告

本报告记录对 1.0beta2 工程的**最终一轮静态审查**结果。在前两轮已修复进度记账、弹性区自愈、Content-Range 校验、长时任务保活等问题的基础上，本轮聚焦"降级路径与遗漏分支"，发现并修复 4 项真实问题（其中 2 项为 S 级数据损坏/内存风险）。

审查日期：2026-12-05
审查范围：`entry/src/main/ets/**` 全部 25 个 ArkTS 源文件、全部 JSON5 配置。
审查方法：逐行控制流分析 + 跨方法状态一致性核对 + 全量静态校验（括号/import/JSON5）。

---

## 一、结论摘要

| 类别 | 发现数 | 已修复 | 说明 |
| --- | --- | --- | --- |
| 严重（OOM / 数据损坏） | 2 | 2 | Range 探测 OOM 遗漏分支、单流截断文件被标完成 |
| 中等（取消失效 / 落盘失败） | 2 | 2 | 单流假死无法取消、跨文件系统 rename 失败且无 SHA-256 |
| 回归 | 0 | — | 第 1、2 轮修复项本轮复核均保持有效 |

---

## 二、严重漏洞（S 级）

### S1. `probeSize` 带 Range 分支仍存在整文件 OOM（第 1 轮 S4 遗漏）

- **位置**：`ChunkDownloader.ets` `probeSize`
- **问题**：第 1 轮把"无 Range 探测"从整文件 GET 改为 HEAD，但**带 Range 分支仍用 **`GET`** + **`expectDataType: STRING`** + **`Range: bytes=0-0`。当 CDN 忽略 Range 返回 `200` 整文件时，`request()` 回调的 `data` 仍是完整响应体字符串——服务器忽略 Range 恰恰是本项目会遇到的场景（`RANGE_IGNORED` 回退路径），大文件必然 OOM。第 1 轮 S4 只修了一半。
- **修复**：拆分为两条安全路径：
  - `probeSizeByHead`：`HEAD` 只读 `Content-Length`，无响应体；
  - `probeSizeByStream`：流式 `GET` + `Range: bytes=0-0`，在 `headersReceive`/`dataReceive` 收到响应头后立即解析 `Content-Range` 并 `destroy()`，绝不缓存响应体；返回 200（Range 被忽略）时返回 0，交由 `getTotalSize` 降级 HEAD。

### S2. 单流回退截断响应被标记为 completed（损坏文件）

- **位置**：`ChunkDownloader.ets` `downloadFull` 的 `dataEnd`
- **问题**：`dataEnd` 只判断 `written > 0` 就返回 `OK`。当服务器提前结束连接（响应体少于声明的 `Content-Length`）时，`written < expected` 却仍被判成功，`runSingleStream` 随后把残缺文件重命名入库并标记 `COMPLETED`。分片路径有三重完整性闸门，单流回退路径却完全无长度校验——这是数据完整性防线上的缺口。
- **修复**：`dataEnd` 中当 `expected > 0` 时要求 `written === expected` 才算成功，否则判 `FAILED` 并附"疑似截断"错误。总大小未知（`expected <= 0`）时保留原宽松判断。

---

## 三、中等漏洞（M 级）

### M1. 单流回退假死连接无法被暂停/删除中断

- **位置**：`ChunkDownloader.ets` `downloadFull`
- **问题**：取消标志 `cancelFlag` 只在 `dataReceive` 回调里检查。连接卡住时无数据到达，暂停/删除置位后请求不会中断（`readTimeout=0`），与第 1 轮 M1（分片路径）同源，但单流路径遗漏。
- **修复**：新增 200ms 独立轮询定时器检查 `cancelFlag`，命中立即 `finish(PREEMPTED)`；定时器在 `cleanup()` 中统一清理，异常路径不泄漏。

### M2. 单流落盘跨文件系统 rename 失败 + 缺 SHA-256

- **位置**：`DownloadManager.ets` `runSingleStream`
- **问题**：
  1. `tmpPath` 位于 `cacheDir`，`finalPath` 可能是用户在设置页自定义的下载目录（可在不同文件系统），`fileIo.renameSync` 跨文件系统会抛错，导致回退下载完成后落盘失败、任务被误标失败；
  2. 分片路径完成后计算并落库 SHA-256，单流路径无此步骤，导致同一应用内两种下载方式的结果元数据不一致。
- **修复**：`renameSync` 失败时降级为 `copyFile`（256KB 逐块复制）；单流完成后与分片路径一致地计算 SHA-256 并落库。新增 `copyFile` 静态辅助方法。

---

## 四、静态校验结果

- 25 个 ArkTS 源文件括号/结构平衡：全部通过（用词法级扫描器排除注释、字符串、模板字符串与正则字面量干扰）
- 所有相对 `import` 目标文件存在：全部通过
- 所有 JSON5 配置可解析：全部通过
- 本轮新增符号（`probeSizeByHead`/`probeSizeByStream`/`copyFile`/单流 `cancelTimer`）引用一致：通过

> 说明：本工程需在 DevEco Studio 5.0+（SDK 5.0.0/12）做最终编译验证。Kit API 字段按官方公开命名编写，若目标 SDK 微调按编译提示修正即可；所有新增逻辑均有 `try/catch` 兜底，不影响下载主流程。
