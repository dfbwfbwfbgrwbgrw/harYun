import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { TaskInfo, TaskStatus, DownloadPhase, Platform, newTaskInfo } from '../model/DownloadTask';
import { DownloadTaskDao } from '../data/db/DownloadTaskDao';
import { SettingsRepository } from '../data/prefs/SettingsRepository';
import { EventBus } from '../common/EventBus';
import { Logger, redactUrl } from '../common/Logger';
import { GlobalContext } from '../common/GlobalContext';
import { StorageGuard } from '../common/StorageGuard';
import { FileHasher } from '../common/FileHasher';
import { NetworkMonitor } from '../common/NetworkMonitor';
import { delay, liveViewIdOf } from '../common/Utils';
import { ChunkDownloader, ChunkOutcome, ChunkResult, ChunkParams, PreemptFlag } from './ChunkDownloader';
import { ElasticAllocator, ByteRange } from './ElasticAllocator';
import { BackgroundKeepAlive } from './BackgroundKeepAlive';
import { LiveViewController } from '../liveview/LiveViewController';

const TAG: string = 'DownloadMgr';

// ---- 分片规划常量（与 Kotlin DownloadManager 一致）----
/** 单文件 Range 分片安全上限：迅雷等 CDN 超过约 8 路会降级为 200 整文件 */
const RANGE_WORKERS_CAP: number = 8;
/** 错峰建连：第 i 个分片首次请求前延迟 min(i,8)*25ms，平摊 TCP/TLS 突发 */
const STAGGER_CAP: number = 8;
const STAGGER_MS: number = 25;
/** 单片最小字节：256KB（分片数上限阀） */
const MIN_CHUNK_BYTES: number = 256 * 1024;
/** 全进程在飞分片上限（内存/句柄兜底） */
const MAX_INFLIGHT_CHUNKS: number = 64;

// ---- 慢连接抢占常量（治「收尾塌到 KB 级」，勿删）----
const PREEMPT_TICK_MS: number = 5000;
const PREEMPT_MIN_BPS: number = 12 * 1024;
const PREEMPT_MIN_AGE_MS: number = 15000;
const PREEMPT_COOLDOWN_MS: number = 10000;
const PREEMPT_MIN_REMAIN: number = 128 * 1024;
const PREEMPT_MAX: number = 3;
const PREEMPT_PER_TICK: number = 2;
const PREEMPT_ENDGAME_INFLIGHT: number = 3;
const PREEMPT_ENDGAME_MIN_AGE_MS: number = 3000;
/** CDN 偶发 200 容忍次数，超过才回退单流 */
const RANGE_IGNORED_TOLERANCE: number = 3;
/** 单片最大重试次数：超过则拒绝标记完成（防止产出缺字节的损坏文件） */
const MAX_CHUNK_RETRIES: number = 6;
/** 重试退避基数 */
const RETRY_BACKOFF_MS: number = 400;

/** 进度落盘节流（ANR 历史：必须按时间，不能按字节） */
const PROGRESS_PERSIST_MS: number = 500;
/** 合并阶段进度上报节流 */
const MERGE_REPORT_MS: number = 300;

/** 在飞分片采样状态（慢连接抢占判定依据，永久结构勿删） */
class InflightChunk {
  key: string;
  start: number;
  size: number;
  worker: number;
  bytes: number = 0;
  startedAtMs: number = Date.now();
  lastBytes: number = 0;
  lastAtMs: number = Date.now();
  lastBps: number = 0;
  preemptCount: number = 0;
  lastPreemptAtMs: number = 0;
  flag: PreemptFlag;

  constructor(key: string, start: number, size: number, worker: number, flag: PreemptFlag) {
    this.key = key;
    this.start = start;
    this.size = size;
    this.worker = worker;
    this.flag = flag;
  }
}

/** 工作项：主池/弹性区领到的一片 */
interface WorkItem {
  start: number;
  end: number;
  partPath: string;
  key: string;
}

/** 单次运行上下文（每个任务一条 runTask 一个） */
interface RunContext {
  task: TaskInfo;
  total: number;
  chunkSize: number;
  chunkDir: string;
  chunkCount: number;
  mainPoolCount: number;
  elasticStart: number;
  workers: number;
  headers: Record<string, string>;
  cancelled: boolean;
  fallback: boolean;
  rangeIgnoredCount: number;
  baseBytes: number;               // 已完成分片累计字节
  mainIndex: number;               // 主池领片游标
  allocator: ElasticAllocator;
  inflight: InflightChunk[];
  mainRanges: ByteRange[];
  /** 每个分片 key 当前已落盘字节数（进度唯一真源，取代易重复的 baseBytes 累加） */
  partBytes: Map<string, number>;
  /** 每个分片 key 的累计失败次数（单片内重试计数） */
  retryCounts: Map<string, number>;
  /** 超过重试上限仍失败的分片 key（合并前校验会据此拒绝完成） */
  deadKeys: Set<string>;
  lastPersistMs: number;
  watchdogTimer: number;
  lastMergeReportMs: number;
}

/**
 * 全局限速器（档位 0 不限速）。
 * ★ 第2轮重写：原令牌桶在 await 期间多 worker 并发会重复扣减/竞态，且等待后未推进
 *   令牌基准导致限速失效。改用「累积债务模型」：每次消费记录应付时刻，超出即等待到
 *   应付时刻，天然串行化所有并发 worker 的债务，天然精确且无竞态。
 */
class SpeedLimiter {
  private limitBps: number = 0;
  /** 已消费字节对应的「应付完成时刻」；下一个请求不得早于此 */
  private debtUntilMs: number = 0;

  setLimit(bps: number): void {
    this.limitBps = Math.max(0, bps);
    if (this.limitBps <= 0) {
      this.debtUntilMs = 0;
    }
  }

  async wait(bytes: number): Promise<void> {
    if (this.limitBps <= 0 || bytes <= 0) {
      return;
    }
    const now: number = Date.now();
    // 债务基准不能落后于当前时间（空闲后重新计时）
    const baseMs: number = Math.max(now, this.debtUntilMs);
    const payMs: number = bytes / this.limitBps * 1000;
    this.debtUntilMs = baseMs + payMs;
    const waitMs: number = this.debtUntilMs - Date.now();
    if (waitMs > 0) {
      await delay(Math.min(waitMs, 60_000));
    }
  }
}

/**
 * 下载引擎：移植 Kotlin DownloadManager 的「任务池 + 弹性区」模型。
 * - Range 分片并发 + 断点续传（plan.txt 签名保证跨会话区间不错位）
 * - 弹性区按实测速度自适应块大小 + 尾部收缩（消除拖尾塌缩）
 * - 慢连接抢占（看门狗置位 → 断旧连接换新连接续传，不丢字节）
 * - 进度内存高频展示 / DB 低频落盘；合并阶段单独进度
 * - DATA_TRANSFER 长时任务 + 实况窗（后台长时间高速下载）
 */
export class DownloadManager {
  private static instance: DownloadManager | undefined = undefined;

  private context: common.Context;
  private dao: DownloadTaskDao = new DownloadTaskDao();
  private settings: SettingsRepository = new SettingsRepository();
  private keepAlive!: BackgroundKeepAlive;
  private liveView!: LiveViewController;

  private tasks: TaskInfo[] = [];
  private activeIds: Set<number> = new Set();
  private cancelFlags: Map<number, PreemptFlag> = new Map();
  private contexts: Map<number, RunContext> = new Map();
  private speedLimiter: SpeedLimiter = new SpeedLimiter();
  private liveViewTaskId: number = -1;
  private cancelCallback: (info: object) => void = (): void => {};
  /** 看门狗定时器按任务 id 登记，保证任何退出路径（含异常）都能清理 */
  private watchdogTimers: Map<number, number> = new Map<number, number>();

  private initPromise: Promise<void> | undefined = undefined;

  private constructor(context: common.Context) {
    this.context = context;
  }

  static getInstance(context: common.Context): DownloadManager {
    if (!DownloadManager.instance) {
      // ★ 优先使用 Application 级 context：UIAbility context 在 Ability 销毁后会失效，
      //   而后台长时任务/实况窗/文件读写(Http) 都可能在 UIAbility 重建后继续。
      let safeCtx: common.Context = context;
      try {
        if (GlobalContext.isReady()) {
          safeCtx = GlobalContext.get();
        }
      } catch (e) {
        safeCtx = context;
      }
      DownloadManager.instance = new DownloadManager(safeCtx);
    }
    return DownloadManager.instance;
  }

  /**
   * 幂等初始化：并发调用只执行一次，返回同一个 Promise。
   * ★ 修复初始化竞态：EntryAbility.onCreate 与各页面 aboutToAppear 可能同时触发，
   *   原先 init() 可被多次调用且 UI 可能在 DAO 就绪前访问引擎。
   */
  static initOnce(context: common.Context): Promise<void> {
    const mgr: DownloadManager = DownloadManager.getInstance(context);
    if (!mgr.initPromise) {
      mgr.initPromise = mgr.init();
    }
    return mgr.initPromise;
  }

  /** 等待引擎就绪；UI 操作引擎前应先 await 此方法 */
  ready(): Promise<void> {
    if (!this.initPromise) {
      this.initPromise = this.init();
    }
    return this.initPromise;
  }

  async init(): Promise<void> {
    await this.dao.init(this.context);
    await this.settings.init(this.context);
    this.keepAlive = new BackgroundKeepAlive(this.context);
    this.liveView = new LiveViewController(this.context);
    this.speedLimiter.setLimit(await this.settings.getSpeedLimit());
    this.tasks = await this.dao.queryAll();
    EventBus.emitTasks(this.tasks.slice());

    // 用户划掉长时任务通知 / 系统取消：把所有在跑的任务标记为暂停
    this.cancelCallback = (info: object): void => {
      Logger.warn(TAG, `长时任务被取消 ${JSON.stringify(info)}`);
      for (const id of this.activeIds) {
        const flag: PreemptFlag | undefined = this.cancelFlags.get(id);
        if (flag) {
          flag.value = true;
        }
        const ctx: RunContext | undefined = this.contexts.get(id);
        if (ctx) {
          ctx.cancelled = true;
        }
        // ★ 同步任务状态为 PAUSED：否则 UI 会一直显示「下载中」但进度停滞
        const task: TaskInfo | undefined = this.findTask(id);
        if (task) {
          task.status = TaskStatus.PAUSED;
          task.speed = 0;
          void this.dao.updateStatus(id, TaskStatus.PAUSED, '', task.savePath, 0);
        }
      }
      this.emit();
    };
    this.keepAlive.registerCancelCallback(this.cancelCallback);
    Logger.info(TAG, '引擎初始化完成');

    // ★ 应用重启自动续传：上次进程被杀时 DOWNLOADING 已被 DAO 归一为 PAUSED，
    //   若用户开启「自动续传」，延迟短暂时间后自动恢复（避开启动高峰与网络尚未就绪）。
    if (await this.settings.isAutoStart()) {
      const resumable: number[] = this.tasks
        .filter((t: TaskInfo): boolean => t.status === TaskStatus.PAUSED)
        .map((t: TaskInfo): number => t.id);
      if (resumable.length > 0) {
        Logger.info(TAG, `自动续传 ${resumable.length} 个任务`);
        setTimeout((): void => {
          for (const id of resumable) {
            this.resume(id);
          }
        }, 1500);
      }
    }
  }

  getTasks(): TaskInfo[] {
    return this.tasks.slice();
  }

  private findTask(id: number): TaskInfo | undefined {
    return this.tasks.find((t: TaskInfo): boolean => t.id === id);
  }

  private emit(): void {
    EventBus.emitTasks(this.tasks.slice());
  }

  /** 入队一个新下载任务 */
  async enqueue(url: string, fileName: string, headers: Record<string, string>,
    platform: string, sizeHint: number = 0): Promise<TaskInfo> {
    const task: TaskInfo = newTaskInfo(0, url, fileName, JSON.stringify(headers), platform, sizeHint);
    task.id = await this.dao.insert(task);
    this.tasks.unshift(task);
    this.emit();
    Logger.info(TAG, `入队 id=${task.id} file=${fileName} origin=${redactUrl(url)}`);
    return task;
  }

  /** 启动任务（非阻塞：后台协程式运行） */
  start(id: number): void {
    const task: TaskInfo | undefined = this.findTask(id);
    if (!task || this.activeIds.has(id)) {
      return;
    }
    void this.runTask(id);
  }

  /** 暂停：置取消标志，runTask 在检查点退出；进度以磁盘 part 长度回写 */
  async pause(id: number): Promise<void> {
    const task: TaskInfo | undefined = this.findTask(id);
    if (!task) {
      return;
    }
    const flag: PreemptFlag | undefined = this.cancelFlags.get(id);
    if (flag) {
      flag.value = true;
    }
    const ctx: RunContext | undefined = this.contexts.get(id);
    if (ctx) {
      ctx.cancelled = true;
      const diskBytes: number = await this.sumPartBytes(ctx);
      task.downloadedSize = Math.min(diskBytes, task.totalSize || diskBytes);
    }
    task.status = TaskStatus.PAUSED;
    task.speed = 0;
    this.emit();
    void this.dao.updateStatus(id, TaskStatus.PAUSED, '', task.savePath, 0);
  }

  /** 继续暂停的任务 */
  resume(id: number): void {
    const task: TaskInfo | undefined = this.findTask(id);
    if (!task || this.activeIds.has(id)) {
      return;
    }
    if (task.status === TaskStatus.COMPLETED) {
      return;
    }
    task.status = TaskStatus.PENDING;
    this.emit();
    this.start(id);
  }

  /** 删除任务（可选删除本地文件与分片缓存） */
  async remove(id: number, deleteLocal: boolean = false): Promise<void> {
    const task: TaskInfo | undefined = this.findTask(id);
    if (!task) {
      return;
    }
    await this.pause(id);
    // ★ 第2轮修复：等待任务真正退出（请求中断需要时间），避免删除后仍写盘/重建分片
    const deadline: number = Date.now() + 2000;
    while (this.activeIds.has(id) && Date.now() < deadline) {
      await delay(50);
    }
    if (deleteLocal && task.savePath.length > 0) {
      try {
        fileIo.unlinkSync(task.savePath);
      } catch (e) {
        Logger.warn(TAG, `删除本地文件失败 ${JSON.stringify(e)}`);
      }
    }
    const chunkDir: string = `${this.context.cacheDir}/download_tmp/${id}`;
    await DownloadManager.deleteDirRecursive(chunkDir);
    await this.dao.delete(id);
    this.tasks = this.tasks.filter((t: TaskInfo): boolean => t.id !== id);
    this.emit();
  }

  /** 更新全局限速 */
  async applySpeedLimit(bps: number): Promise<void> {
    this.speedLimiter.setLimit(bps);
    await this.settings.setSpeedLimit(bps);
  }

  // ==================== 任务主流程 ====================

  private async runTask(id: number): Promise<void> {
    const task: TaskInfo | undefined = this.findTask(id);
    if (!task) {
      return;
    }
    this.activeIds.add(id);
    const cancelFlag: PreemptFlag = new PreemptFlag();
    this.cancelFlags.set(id, cancelFlag);
    task.status = TaskStatus.DOWNLOADING;
    task.speed = 0;
    task.remainMillis = -1;
    task.phase = DownloadPhase.DOWNLOADING;
    task.mergePercent = -1;
    this.emit();
    await this.dao.updateStatus(id, TaskStatus.DOWNLOADING, '', '', 0);
    await this.keepAlive.acquire();
    EventBus.emitActive(true);

    // 实况窗绑定到第一个在跑的任务（同一时刻只展示一条，避免互相覆盖）
    if (this.liveViewTaskId < 0) {
      this.liveViewTaskId = id;
      await this.liveView.init(this.keepAlive.notificationId);
      this.liveView.bindTask(id, liveViewIdOf(id));
      await this.liveView.start(task.fileName, '连接中');
    }

    Logger.info(TAG, `runTask: id=${id} file=${task.fileName} origin=${redactUrl(task.url)}`);
    let headers: Record<string, string> = {};
    try {
      headers = JSON.parse(task.headersJson) as Record<string, string>;
    } catch (e) {
      headers = {};
    }

    try {
      // ---- 探测总大小（Range 0-0 的 Content-Range 才是真实大小）----
      let total: number = await ChunkDownloader.getTotalSize(task.url, headers);
      if (cancelFlag.value) {
        return;
      }
      if (total <= 0) {
        total = task.totalSize > 0 ? task.totalSize : 0;
      }
      if (total <= 0) {
        // 服务器不给大小：降级单流（流式下载）
        Logger.warn(TAG, `id=${id} 无法确定总大小，降级单流`);
        await this.runSingleStream(id, task, headers, cancelFlag);
        return;
      }
      task.totalSize = total;
      task.downloadedSize = Math.min(task.downloadedSize, total);
      await this.dao.updateProgress(id, task.downloadedSize, TaskStatus.DOWNLOADING, total);

      // ★ 第2轮新增：下载前空间预检（CoreFileKit statfs），避免写满导致损坏/反复重试
      const cacheRoot: string = `${this.context.cacheDir}/download_tmp`;
      DownloadManager.ensureDir(cacheRoot);
      const spaceErr: string | null = StorageGuard.check(cacheRoot, total);
      if (spaceErr) {
        throw new Error(spaceErr);
      }

      const threads: number = await this.settings.threadsForPlatform(task.platform);
      const chunkCount: number = DownloadManager.chunkCountFor(total, threads);
      const chunkSize: number = Math.ceil(total / chunkCount);
      const chunkDir: string = `${this.context.cacheDir}/download_tmp/${id}`;
      DownloadManager.ensureDir(chunkDir);

      // ---- 分片计划签名：跨会话改线程数或大小变化 → 旧 part 区间错位，清空重下 ----
      const mainPoolCount: number = Math.max(1, Math.min(chunkCount, Math.floor(chunkCount * 0.7)));
      const elasticStart: number = mainPoolCount * chunkSize;
      const plan: string = `chunks=${chunkCount} total=${total} main=${mainPoolCount}`;
      const planPath: string = `${chunkDir}/plan.txt`;
      if (DownloadManager.exists(planPath) && DownloadManager.readText(planPath) !== plan) {
        Logger.warn(TAG, `id=${id} 分片计划变化，清空旧分片重下`);
        await DownloadManager.deleteDirRecursive(chunkDir);
        DownloadManager.ensureDir(chunkDir);
      }
      DownloadManager.writeText(planPath, plan);
      task.chunkCount = chunkCount;
      task.plannedTotalSize = total;
      await this.dao.update(task);

      // 实际并发：迅雷封顶 8（CDN 200 降级阈值）；其他平台受全进程在飞上限兜底
      const isXunlei: boolean = task.platform === Platform.XUNLEI || task.url.includes('xunlei');
      const effectiveWorkers: number = isXunlei
        ? Math.max(1, Math.min(threads, RANGE_WORKERS_CAP))
        : Math.max(1, threads);
      const workers: number = Math.min(effectiveWorkers, MAX_INFLIGHT_CHUNKS);

      const ctx: RunContext = {
        task: task,
        total: total,
        chunkSize: chunkSize,
        chunkDir: chunkDir,
        chunkCount: chunkCount,
        mainPoolCount: mainPoolCount,
        elasticStart: elasticStart,
        workers: workers,
        headers: headers,
        cancelled: false,
        fallback: false,
        rangeIgnoredCount: 0,
        baseBytes: 0,
        mainIndex: 0,
        allocator: new ElasticAllocator(total, elasticStart, workers, chunkSize),
        inflight: [],
        mainRanges: DownloadManager.buildMainRanges(chunkCount, mainPoolCount, chunkSize, total),
        partBytes: new Map<string, number>(),
        retryCounts: new Map<string, number>(),
        deadKeys: new Set<string>(),
        lastPersistMs: 0,
        watchdogTimer: -1,
        lastMergeReportMs: 0,
      };
      this.contexts.set(id, ctx);
      task.chunkCountActual = workers;
      this.emit();

      // 断点续传：扫描已有 part，累计已完成字节、跳过已完成区间
      await this.resumeFromDisk(ctx);

      // 看门狗：速度采样 + 慢连接抢占 + 进度上报（每 1 秒）
      ctx.watchdogTimer = setInterval((): void => {
        this.watchdog(ctx, cancelFlag);
      }, 1000);
      this.watchdogTimers.set(id, ctx.watchdogTimer);

      // ---- worker 池：循环领片，慢片不阻塞其他线程 ----
      const workerJobs: Promise<void>[] = [];
      for (let w: number = 0; w < workers; w++) {
        workerJobs.push(this.runWorker(ctx, w, cancelFlag));
      }
      await Promise.all(workerJobs);
      if (ctx.watchdogTimer >= 0) {
        clearInterval(ctx.watchdogTimer);
        ctx.watchdogTimer = -1;
        this.watchdogTimers.delete(id);
      }
      if (cancelFlag.value || ctx.cancelled) {
        return;
      }

      if (ctx.fallback) {
        // 多数分片 Range 被忽略 → 回退单流整文件重下
        Logger.warn(TAG, `id=${id} Range 被 CDN 忽略，回退单流`);
        await this.runSingleStream(id, task, headers, cancelFlag, chunkDir);
        return;
      }

      // ---- 合并前完整性校验：绝不产出缺字节的损坏文件 ----
      const integrity: string = await this.verifyIntegrity(ctx);
      if (integrity.length > 0) {
        throw new Error(`分片完整性校验失败：${integrity}`);
      }

      // ---- 合并分片 ----
      await this.mergeChunks(ctx, cancelFlag);
      if (cancelFlag.value || ctx.cancelled) {
        return;
      }
      const finalPath: string = await this.finalPath(task.fileName);
      await DownloadManager.mergeToFinal(ctx, finalPath);
      task.savePath = finalPath;
      task.status = TaskStatus.COMPLETED;
      task.downloadedSize = task.totalSize;
      task.mergePercent = 100;
      task.speed = 0;
      this.emit();
      await this.dao.updateStatus(id, TaskStatus.COMPLETED, '', finalPath, 0);
      if (this.liveViewTaskId === id) {
        await this.liveView.stop(task.fileName, true, '');
      }
      Logger.info(TAG, `id=${id} 下载完成 → ${finalPath}`);

      // ★ 第2轮新增：用 @kit.CryptoArchitectureKit 计算完整文件 SHA-256 并落库
      //   （对应原 Kotlin「全量 SHA-256」能力；摘要异步计算，失败不影响下载完成）
      const sha: string = await FileHasher.sha256File(finalPath);
      if (sha.length > 0) {
        task.sha256 = sha;
        await this.dao.updateSha256(id, sha);
        this.emit();
        Logger.info(TAG, `id=${id} SHA-256=${sha}`);
      }
    } catch (e) {
      const err: Error = e as Error;
      // ★ 第2轮修复：被用户暂停/删除的任务不应被标记为 FAILED
      if (cancelFlag.value) {
        Logger.info(TAG, `id=${id} 已取消，忽略退出异常 ${err.message}`);
      } else {
        Logger.error(TAG, `id=${id} 任务异常 ${err.message}`);
        task.status = TaskStatus.FAILED;
        task.errorMsg = err.message;
        task.speed = 0;
        this.emit();
        await this.dao.updateStatus(id, TaskStatus.FAILED, err.message, '', 0);
        if (this.liveViewTaskId === id) {
          await this.liveView.stop(task.fileName, false, err.message);
        }
      }
    } finally {
      // ★ 异常路径兜底清理看门狗定时器
      const leakedTimer: number | undefined = this.watchdogTimers.get(id);
      if (leakedTimer !== undefined) {
        clearInterval(leakedTimer);
        this.watchdogTimers.delete(id);
      }
      this.activeIds.delete(id);
      this.cancelFlags.delete(id);
      this.contexts.delete(id);
      EventBus.emitActive(this.activeIds.size > 0);
      await this.keepAlive.release();
      if (this.liveViewTaskId === id) {
        this.liveViewTaskId = -1;
        // 若还有在跑的任务，把实况窗切给下一个
        const next: number | undefined = Array.from(this.activeIds)[0];
        if (next !== undefined) {
          const nt: TaskInfo | undefined = this.findTask(next);
          if (nt) {
            this.liveViewTaskId = next;
            await this.liveView.init(this.keepAlive.notificationId);
            this.liveView.bindTask(next, liveViewIdOf(next));
            await this.liveView.start(nt.fileName, '连接中');
          }
        }
      }
    }
  }

  /**
   * 分片 worker：领到一片后在当前 worker 内重试到成功/超限，再领下一片。
   * ★ 关键修复：失败/被抢占的分片绝不因游标前进而永久丢弃——那样合并会产出
   *   缺字节的损坏文件，却被错误标记为 COMPLETED。这里在单片内循环续传，
   *   超限则记入 deadKeys，合并前完整性校验据此拒绝完成。
   */
  private async runWorker(ctx: RunContext, worker: number, cancelFlag: PreemptFlag): Promise<void> {
    // 错峰建连：避免同一瞬间几十路 TCP/TLS 握手
    await delay(Math.min(worker, STAGGER_CAP) * STAGGER_MS);
    while (!cancelFlag.value && !ctx.cancelled) {
      const item: WorkItem | undefined = this.takeWork(ctx, worker);
      if (!item) {
        return;
      }
      const expectedSize: number = item.end - item.start + 1;
      let retryCount: number = ctx.retryCounts.get(item.key) ?? 0;
      let done: boolean = false;

      // 单片内循环：每次从磁盘实际长度续传，不丢已写字节
      while (!cancelFlag.value && !ctx.cancelled && !done) {
        const existing: number = DownloadManager.fileSize(item.partPath);
        if (existing >= expectedSize) {
          // ★ 修复重复计数：已完成分片用 credit 校正（resumeFromDisk 可能已计入），不再 +=
          this.credit(ctx, item.key, item.partPath);
          ctx.retryCounts.delete(item.key);
          done = true;
          break;
        }
        const from: number = item.start + existing;
        const preempt: PreemptFlag = new PreemptFlag();
        const inflight: InflightChunk = new InflightChunk(item.key, item.start, expectedSize, worker, preempt);
        ctx.inflight.push(inflight);

        const params: ChunkParams = {
          url: ctx.task.url,
          headers: ctx.headers,
          from: from,
          end: item.end,
          unknownTotal: false,
          partPath: item.partPath,
          partOffset: existing,
          expected: item.end - from + 1,
          preempt: preempt,
          cancel: cancelFlag,  // ★ 暂停/删除时中断当前请求
          onBytes: (bytes: number): void => {
            inflight.bytes += bytes;
          },
        };
        const result: ChunkResult = await ChunkDownloader.downloadChunkOnce(params);
        ctx.inflight = ctx.inflight.filter((c: InflightChunk): boolean => c !== inflight);
        // ★ 第2轮：无论成败都把磁盘真值同步到进度。inflight 已移除，watchdog 不再重复累加；
        //   这样 PREEMPTED/FAILED 已写入的字节不会回退，也不会与续传记账重复。
        this.credit(ctx, item.key, item.partPath);

        if (result.outcome === ChunkOutcome.OK) {
          ctx.retryCounts.delete(item.key);
          await this.speedLimiter.wait(result.written);
          done = true;
          break;
        }

        if (result.outcome === ChunkOutcome.RANGE_IGNORED) {
          ctx.rangeIgnoredCount++;
          if (ctx.rangeIgnoredCount > RANGE_IGNORED_TOLERANCE) {
            ctx.fallback = true;
            return;
          }
        }

        // FAILED / RANGE_IGNORED / PREEMPTED：计数后退避重试（PREEMPTED 换新连接续传）
        retryCount++;
        ctx.retryCounts.set(item.key, retryCount);
        if (retryCount >= MAX_CHUNK_RETRIES) {
          ctx.deadKeys.add(item.key);
          Logger.error(TAG, `id=${ctx.task.id} ${item.key} 重试 ${retryCount} 次放弃：${result.error}`);
          done = true;   // 放弃该片，交由合并前完整性校验拦截
          break;
        }
        Logger.warn(TAG, `id=${ctx.task.id} ${item.key} 第 ${retryCount} 次未成功，续传重试：${result.error}`);
        await delay(RETRY_BACKOFF_MS * Math.min(retryCount, 5));
      }
    }
  }

  /** 供合并前调用：是否存在超过重试上限的失败分片 */
  private hasDeadChunks(ctx: RunContext): boolean {
    return ctx.deadKeys.size > 0;
  }

  /** 领一片：主池按顺序，主池耗尽后从弹性区按序领块 */
  private takeWork(ctx: RunContext, worker: number): WorkItem | undefined {
    if (ctx.mainIndex < ctx.mainRanges.length) {
      const r: ByteRange = ctx.mainRanges[ctx.mainIndex];
      ctx.mainIndex++;
      return {
        start: r.start, end: r.end,
        partPath: `${ctx.chunkDir}/part_${ctx.mainIndex - 1}`,
        key: `m${ctx.mainIndex - 1}`,
      };
    }
    const e: ByteRange | undefined = ctx.allocator.take();
    if (!e) {
      return undefined;
    }
    // worker 参数保留给未来调试面板；当前弹性区按字节顺序分配
    void worker;
    return {
      start: e.start, end: e.end,
      partPath: `${ctx.chunkDir}/seg_${e.start}_${e.end}.part`,
      key: `seg@${e.start}`,
    };
  }

  /**
   * ★ 进度唯一真源：按分片 key 记账，把某片的 baseBytes 校正到磁盘真实字节。
   * 采用「增量校正」而非「累加」，无论重复调用、续传、抢占重试都不会重复计数。
   */
  private credit(ctx: RunContext, key: string, partPath: string): void {
    const actual: number = DownloadManager.fileSize(partPath);
    const accounted: number = ctx.partBytes.get(key) ?? 0;
    ctx.baseBytes += actual - accounted;
    ctx.partBytes.set(key, actual);
    if (ctx.baseBytes < 0) {
      ctx.baseBytes = 0;
    }
  }

  /** 断点续传：累计磁盘已完成字节，弹性区跳过完整 seg 块 */
  private async resumeFromDisk(ctx: RunContext): Promise<void> {
    // ★ 用 credit 逐片记账，避免直接累加 done 与 worker 的 baseBytes 重复
    for (let i: number = 0; i < ctx.mainRanges.length; i++) {
      const r: ByteRange = ctx.mainRanges[i];
      const size: number = DownloadManager.fileSize(`${ctx.chunkDir}/part_${i}`);
      const expected: number = r.end - r.start + 1;
      if (size > 0) {
        // 只记实际长度，超额（异常）截断到规划长度，防止 baseBytes 虚高
        const capped: number = Math.min(size, expected);
        ctx.partBytes.set(`m${i}`, capped);
        ctx.baseBytes += capped;
      }
    }
    // 弹性区：扫描 seg 文件。★ 修复缺口漏洞：只跳过「从 elasticStart 起连续无缝」的完整块，
    //   一旦遇到缺口就停止推进 nextStart，否则缺口区间会被 allocator 跳过而永远不下载，
    //   最终 verifyIntegrity 反复失败、任务永远无法恢复。
    try {
      const names: string[] = await fileIo.listFile(ctx.chunkDir);
      const segs: Array<{ s: number; e: number; size: number }> = [];
      for (const name of names) {
        if (!name.startsWith('seg_') || !name.endsWith('.part')) {
          continue;
        }
        const m: RegExpExecArray | null = /^seg_(\d+)_(\d+)\.part$/.exec(name);
        if (!m) {
          continue;
        }
        const s: number = Number(m[1]);
        const e: number = Number(m[2]);
        segs.push({ s: s, e: e, size: DownloadManager.fileSize(`${ctx.chunkDir}/${name}`) });
      }
      segs.sort((a: { s: number }, b: { s: number }): number => a.s - b.s);
      let contiguousEnd: number = ctx.elasticStart - 1;
      let gapHit: boolean = false;
      for (const seg of segs) {
        const expected: number = seg.e - seg.s + 1;
        if (!gapHit && seg.s <= contiguousEnd + 1 && seg.size >= expected) {
          // 与已覆盖区间连续且完整：计入并推进
          ctx.partBytes.set(`seg@${seg.s}`, expected);
          ctx.baseBytes += expected;
          contiguousEnd = seg.e;
        } else {
          // ★ 第2轮修复：一旦出现缺口或不完整块，其后所有 seg 边界都会因速度自适应重排，
          //   必须删除，否则旧 seg 会与新边界 seg 重叠合并 → 重复字节导致合并失败。
          gapHit = true;
          try {
            fileIo.unlinkSync(`${ctx.chunkDir}/seg_${seg.s}_${seg.e}.part`);
          } catch (ignore) {
            // ignore
          }
        }
      }
      ctx.allocator.skipTo(contiguousEnd + 1);
    } catch (e) {
      Logger.warn(TAG, `扫描弹性区失败 ${JSON.stringify(e)}`);
    }
    ctx.task.downloadedSize = Math.min(ctx.baseBytes, ctx.total);
    this.emit();
    Logger.info(TAG, `id=${ctx.task.id} 断点恢复 ${ctx.baseBytes}/${ctx.total}`);
  }

  /** 看门狗：1 秒采样速度、判定慢连接抢占、节流落盘与实况窗上报 */
  private watchdog(ctx: RunContext, cancelFlag: PreemptFlag): void {
    if (cancelFlag.value || ctx.cancelled) {
      return;
    }
    const now: number = Date.now();
    let totalBps: number = 0;
    for (const c of ctx.inflight) {
      const dt: number = Math.max(1, now - c.lastAtMs);
      const bps: number = Math.floor((c.bytes - c.lastBytes) * 1000 / dt);
      c.lastBps = bps;
      c.lastBytes = c.bytes;
      c.lastAtMs = now;
      totalBps += bps;
    }
    ctx.allocator.recentSpeedBps = totalBps;

    // ★ 第2轮新增：网络感知门控（NetworkMonitor）。断网时所有连接速度为 0 属正常现象，
    //   此时抢占只会反复断线重连、浪费电量与请求配额，直接跳过抢占判定。
    const netOk: boolean = NetworkMonitor.getInstance().isConnected();
    if (netOk) {
      // 慢连接抢占：收尾（在飞 ≤3）放宽年龄/剩余门槛
      const endgame: boolean = ctx.inflight.length <= PREEMPT_ENDGAME_INFLIGHT;
      const avgPerConn: number = ctx.inflight.length > 0 ? Math.floor(totalBps / ctx.inflight.length) : 0;
      const threshold: number = Math.max(PREEMPT_MIN_BPS, Math.floor(avgPerConn / 2));
      let preempted: number = 0;
      for (const c of ctx.inflight) {
        if (preempted >= PREEMPT_PER_TICK) {
          break;
        }
        const age: number = now - c.startedAtMs;
        const minAge: number = endgame ? PREEMPT_ENDGAME_MIN_AGE_MS : PREEMPT_MIN_AGE_MS;
        const remain: number = c.size - c.bytes;
        const minRemain: number = endgame ? 0 : PREEMPT_MIN_REMAIN;
        if (age < minAge || remain < minRemain) {
          continue;
        }
        if (c.lastBps >= threshold) {
          continue;
        }
        if (c.preemptCount >= PREEMPT_MAX || now - c.lastPreemptAtMs < PREEMPT_COOLDOWN_MS) {
          continue;
        }
        c.preemptCount++;
        c.lastPreemptAtMs = now;
        c.flag.value = true;      // ChunkDownloader 读到即断旧连接、保留已写字节
        preempted++;
        Logger.debug(TAG, `id=${ctx.task.id} 抢占慢连接 ${c.key} ${c.lastBps}B/s`);
      }
    }

    // UI 内存态进度（高频）
    const done: number = Math.min(ctx.total, ctx.baseBytes + ctx.inflight.reduce(
      (sum: number, c: InflightChunk): number => sum + c.bytes, 0));
    ctx.task.downloadedSize = done;
    ctx.task.speed = totalBps;
    ctx.task.remainMillis = totalBps > 0 ? Math.floor((ctx.total - done) / totalBps * 1000) : -1;
    this.emit();

    // DB 进度落盘（按时间节流 500ms，勿改按字节）
    if (now - ctx.lastPersistMs >= PROGRESS_PERSIST_MS) {
      ctx.lastPersistMs = now;
      void this.dao.updateProgress(ctx.task.id, done, TaskStatus.DOWNLOADING, ctx.total);
    }

    // 实况窗（1 秒节流：系统要求数据传输进度必须更新，否则长时任务会被取消）
    if (this.liveViewTaskId === ctx.task.id) {
      const percent: number = ctx.total > 0 ? done * 100 / ctx.total : 0;
      const speedText: string = totalBps > 0 ? `${(totalBps / 1024 / 1024).toFixed(1)} MB/s` : '连接中';
      const remainText: string = ctx.task.remainMillis > 0
        ? `剩余 ${Math.ceil(ctx.task.remainMillis / 1000)} 秒` : '计算中';
      void this.liveView.update(ctx.task.fileName, percent, speedText, remainText);
    }
  }

  /**
   * 合并前完整性校验：逐字节区间核对磁盘分片，确保合并后文件长度恰好等于 total。
   * ★ 这是防「损坏文件被标记完成」的最后一道闸门。任何缺口都会拒绝完成并让任务失败，
   *   用户可「继续」重试（part 文件保留，续传补齐）。
   * @returns 空字符串表示完整；否则返回首个错误描述
   */
  private async verifyIntegrity(ctx: RunContext): Promise<string> {
    if (this.hasDeadChunks(ctx)) {
      const keys: string = Array.from(ctx.deadKeys).join(',');
      return `分片反复失败 ${keys}`;
    }
    // 1) 主池：每个 part_i 必须恰好等于规划区间长度
    for (let i: number = 0; i < ctx.mainRanges.length; i++) {
      const r: ByteRange = ctx.mainRanges[i];
      const expected: number = r.end - r.start + 1;
      const actual: number = DownloadManager.fileSize(`${ctx.chunkDir}/part_${i}`);
      if (actual !== expected) {
        return `主池分片 ${i} 长度 ${actual}，应为 ${expected}`;
      }
    }
    // 2) 弹性区：seg 文件必须无缝覆盖 [elasticStart, total-1]
    let covered: number = ctx.elasticStart;
    if (covered < ctx.total) {
      let names: string[] = [];
      try {
        names = await fileIo.listFile(ctx.chunkDir);
      } catch (e) {
        return `无法列举分片目录：${JSON.stringify(e)}`;
      }
      const segs: Array<{ s: number; e: number }> = [];
      for (const n of names) {
        const m: RegExpExecArray | null = /^seg_(\d+)_(\d+)\.part$/.exec(n);
        if (m) {
          segs.push({ s: Number(m[1]), e: Number(m[2]) });
        }
      }
      segs.sort((a: { s: number; e: number }, b: { s: number; e: number }): number => a.s - b.s);
      for (const seg of segs) {
        if (seg.s > covered) {
          return `弹性区缺口 [${covered}, ${seg.s - 1}] 未下载`;
        }
        if (seg.e < covered) {
          continue; // 与已覆盖区间重叠，跳过（正常不应发生）
        }
        const expected: number = seg.e - seg.s + 1;
        const actual: number = DownloadManager.fileSize(`${ctx.chunkDir}/seg_${seg.s}_${seg.e}.part`);
        if (actual !== expected) {
          return `弹性分片 [${seg.s},${seg.e}] 长度 ${actual}，应为 ${expected}`;
        }
        covered = seg.e + 1;
      }
      if (covered < ctx.total) {
        return `弹性区尾部缺口 [${covered}, ${ctx.total - 1}] 未下载`;
      }
    }
    return '';
  }

  /** 合并分片：每写完一片回调一次进度（300ms 节流），避免界面停在 100% */
  private async mergeChunks(ctx: RunContext, cancelFlag: PreemptFlag): Promise<void> {
    ctx.task.phase = DownloadPhase.MERGING;
    ctx.task.mergePercent = 0;
    this.emit();
    const files: string[] = [];
    // ★ 第2轮修复：主池文件数应为主池区间数，而非总分片数（语义精确）
    for (let i: number = 0; i < ctx.mainRanges.length; i++) {
      const p: string = `${ctx.chunkDir}/part_${i}`;
      if (DownloadManager.exists(p)) {
        files.push(p);
      }
    }
    try {
      const names: string[] = await fileIo.listFile(ctx.chunkDir);
      const segs: string[] = names.filter((n: string): boolean => n.startsWith('seg_') && n.endsWith('.part'))
        .sort((a: string, b: string): number => {
          const ma: RegExpExecArray | null = /^seg_(\d+)_/.exec(a);
          const mb: RegExpExecArray | null = /^seg_(\d+)_/.exec(b);
          return (ma ? Number(ma[1]) : 0) - (mb ? Number(mb[1]) : 0);
        });
      for (const s of segs) {
        files.push(`${ctx.chunkDir}/${s}`);
      }
    } catch (e) {
      Logger.warn(TAG, `列举分片失败 ${JSON.stringify(e)}`);
    }

    let merged: number = 0;
    for (const f of files) {
      if (cancelFlag.value) {
        return;
      }
      merged += DownloadManager.fileSize(f);
      const now: number = Date.now();
      if (now - ctx.lastMergeReportMs >= MERGE_REPORT_MS) {
        ctx.lastMergeReportMs = now;
        const percent: number = ctx.total > 0 ? Math.floor(merged * 100 / ctx.total) : 0;
        ctx.task.mergePercent = percent;
        this.emit();
        if (this.liveViewTaskId === ctx.task.id) {
          void this.liveView.update(ctx.task.fileName, percent, '合并分片中', '即将完成');
        }
      }
    }
    ctx.task.mergePercent = 100;
    this.emit();
    await delay(50);
  }

  /** 单流回退（服务器忽略 Range / 无总大小） */
  private async runSingleStream(id: number, task: TaskInfo, headers: Record<string, string>,
    cancelFlag: PreemptFlag, chunkDir?: string): Promise<void> {
    task.phase = DownloadPhase.SINGLE_STREAM;
    this.emit();
    const dir: string = chunkDir ?? `${this.context.cacheDir}/download_tmp/${id}`;
    DownloadManager.ensureDir(dir);
    const tmpPath: string = `${dir}/full.part`;
    const t0: number = Date.now();
    let lastBytes: number = 0;
    const timer: number = setInterval((): void => {
      const size: number = DownloadManager.fileSize(tmpPath);
      const dt: number = Math.max(1, Date.now() - t0);
      task.speed = Math.floor(size * 1000 / dt);
      task.downloadedSize = size;
      task.remainMillis = task.totalSize > size && task.speed > 0
        ? Math.floor((task.totalSize - size) / task.speed * 1000) : -1;
      this.emit();
      void this.dao.updateProgress(id, size, TaskStatus.DOWNLOADING, task.totalSize);
      if (this.liveViewTaskId === id && task.totalSize > 0) {
        void this.liveView.update(task.fileName, size * 100 / task.totalSize,
          `${(task.speed / 1024 / 1024).toFixed(1)} MB/s`, '单流下载');
      }
    }, 1000);

    let result: ChunkResult;
    try {
      result = await ChunkDownloader.downloadFull({
        url: task.url, headers: headers, from: 0, end: 0, unknownTotal: true,
        partPath: tmpPath, partOffset: 0, expected: task.totalSize > 0 ? task.totalSize : -1,
        preempt: undefined, onBytes: (): void => {},
      }, cancelFlag);
    } finally {
      // ★ 修复定时器泄漏：downloadFull 抛异常时也必须清理，否则持续 emit/写库
      clearInterval(timer);
    }
    if (cancelFlag.value || result.outcome !== ChunkOutcome.OK) {
      throw new Error(`单流下载失败：${result.error || '被取消'}`);
    }
    const finalPath: string = await this.finalPath(task.fileName);
    // ★ 最后轮修复：cacheDir → 用户自定义下载目录可能跨文件系统，renameSync 会失败。
    //   失败时降级为逐块复制，保证单流回退同样能正确落盘。
    try {
      fileIo.renameSync(tmpPath, finalPath);
    } catch (e) {
      Logger.warn(TAG, `单流 rename 失败，改用复制 ${JSON.stringify(e)}`);
      await DownloadManager.copyFile(tmpPath, finalPath);
    }
    task.savePath = finalPath;
    task.status = TaskStatus.COMPLETED;
    task.downloadedSize = task.totalSize > 0 ? task.totalSize : DownloadManager.fileSize(finalPath);
    task.totalSize = task.downloadedSize;
    task.speed = 0;
    this.emit();
    await this.dao.updateStatus(id, TaskStatus.COMPLETED, '', finalPath, 0);
    if (this.liveViewTaskId === id) {
      await this.liveView.stop(task.fileName, true, '');
    }
    // ★ 与分片路径保持一致：单流回退完成后同样计算并落库 SHA-256
    const sha: string = await FileHasher.sha256File(finalPath);
    if (sha.length > 0) {
      task.sha256 = sha;
      await this.dao.updateSha256(id, sha);
      this.emit();
    }
  }

  // ==================== 辅助方法 ====================

  /** 分片数规划：与 Kotlin chunkCountFor 逐行一致（改了会让所有用户断点失效） */
  /** 从 URL 猜测文件名（对应 Kotlin DownloadFileNames） */
  static guessFileName(url: string): string {
    try {
      const u: URL = new URL(url);
      let name: string = decodeURIComponent(u.pathname.substring(u.pathname.lastIndexOf('/') + 1));
      if (name.length === 0) {
        name = 'download.bin';
      }
      // 去掉查询串里常见的 fname 覆盖（部分 CDN 用 ?fname= 指定真实文件名）
      return DownloadManager.sanitizeFileName(name.substring(0, 180));
    } catch (e) {
      return 'download.bin';
    }
  }

  /** 文件名净化：去除路径分隔符与控制字符，防止越权写入沙箱外路径 */
  static sanitizeFileName(name: string): string {
    let out: string = name.replace(/[\/\\]/g, '_');          // 路径分隔符
    out = out.replace(/[\x00-\x1f\x7f]/g, '');              // 控制字符
    out = out.replace(/^\.+$/, 'download.bin');             // 全是点
    out = out.replace(/[. ]+$/, (m: string): string => m.replace(/[. ]/g, '_')); // 结尾的点/空格
    out = out.trim();
    return out.length > 0 ? out : 'download.bin';
  }

  private static chunkCountFor(total: number, threads: number): number {
    if (total <= 0) {
      return 1;
    }
    let bySize: number;
    if (total < 5 * 1024 * 1024) bySize = 1;
    else if (total < 50 * 1024 * 1024) bySize = 8;
    else if (total < 500 * 1024 * 1024) bySize = 32;
    else bySize = 64;
    const want: number = Math.max(bySize, threads * 8);
    return Math.min(want, Math.max(1, Math.floor(total / MIN_CHUNK_BYTES)), 512);
  }

  private static buildMainRanges(chunkCount: number, mainPoolCount: number,
    chunkSize: number, total: number): ByteRange[] {
    const ranges: ByteRange[] = [];
    for (let i: number = 0; i < mainPoolCount; i++) {
      const s: number = i * chunkSize;
      const e: number = Math.min(s + chunkSize - 1, total - 1);
      ranges.push({ start: s, end: e });
    }
    return ranges;
  }

  private async sumPartBytes(ctx: RunContext): Promise<number> {
    let sum: number = 0;
    for (let i: number = 0; i < ctx.mainRanges.length; i++) {
      sum += DownloadManager.fileSize(`${ctx.chunkDir}/part_${i}`);
    }
    try {
      const names: string[] = await fileIo.listFile(ctx.chunkDir);
      for (const n of names) {
        if (n.startsWith('seg_') && n.endsWith('.part')) {
          sum += DownloadManager.fileSize(`${ctx.chunkDir}/${n}`);
        }
      }
    } catch (e) {
      // ignore
    }
    return sum;
  }

  /** 按主池、弹性区字节顺序把所有分片拼进最终文件 */
  private static async mergeToFinal(ctx: RunContext, finalPath: string): Promise<void> {
    const out = fileIo.openSync(finalPath, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    const buf: ArrayBuffer = new ArrayBuffer(256 * 1024);
    let mergedBytes: number = 0;
    const writePath = (path: string): void => {
      const input = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      try {
        while (true) {
          const n: number = fileIo.readSync(input.fd, buf);
          if (n <= 0) {
            break;
          }
          fileIo.writeSync(out.fd, buf.slice(0, n));
          mergedBytes += n;
        }
      } finally {
        fileIo.closeSync(input.fd);
      }
    };
    try {
      // ★ 第2轮修复：主池文件数应为主池区间数，避免读到不存在的 part 序号
      for (let i: number = 0; i < ctx.mainRanges.length; i++) {
        const p: string = `${ctx.chunkDir}/part_${i}`;
        if (DownloadManager.exists(p)) {
          writePath(p);
        }
      }
      const names: string[] = await fileIo.listFile(ctx.chunkDir);
      const segs: string[] = names.filter((n: string): boolean => n.startsWith('seg_') && n.endsWith('.part'))
        .sort((a: string, b: string): number => {
          const ma: RegExpExecArray | null = /^seg_(\d+)_/.exec(a);
          const mb: RegExpExecArray | null = /^seg_(\d+)_/.exec(b);
          return (ma ? Number(ma[1]) : 0) - (mb ? Number(mb[1]) : 0);
        });
      for (const s of segs) {
        writePath(`${ctx.chunkDir}/${s}`);
      }
    } finally {
      fileIo.closeSync(out.fd);
    }
    // ★ 纵深防御：合并结果与预期大小不一致 → 删除残缺文件并抛错，绝不交付损坏文件
    if (mergedBytes !== ctx.total) {
      try {
        fileIo.unlinkSync(finalPath);
      } catch (e) {
        // ignore
      }
      throw new Error(`合并大小不符 ${mergedBytes}/${ctx.total}，已删除残缺文件`);
    }
  }

  private async finalPath(fileName: string): Promise<string> {
    const configured: string = await this.settings.getDownloadDir();
    const dir: string = configured.length > 0 ? configured : `${this.context.filesDir}/download`;
    DownloadManager.ensureDir(dir);
    // ★ 路径遍历防护：无论文件名来自 URL 还是高级选项输入，都强制净化
    const safeName: string = DownloadManager.sanitizeFileName(fileName);
    let candidate: string = `${dir}/${safeName}`;
    // 去重上限 10000，避免极端情况下无限循环
    for (let i: number = 1; DownloadManager.exists(candidate) && i < 10000; i++) {
      const dot: number = safeName.lastIndexOf('.');
      const base: string = dot > 0 ? safeName.substring(0, dot) : safeName;
      const ext: string = dot > 0 ? safeName.substring(dot) : '';
      candidate = `${dir}/${base} (${i})${ext}`;
    }
    return candidate;
  }

  /** 逐块复制文件（跨文件系统 rename 失败时的降级方案） */
  private static async copyFile(src: string, dst: string): Promise<void> {
    const out = fileIo.openSync(dst, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    const input = fileIo.openSync(src, fileIo.OpenMode.READ_ONLY);
    const buf: ArrayBuffer = new ArrayBuffer(256 * 1024);
    try {
      while (true) {
        const n: number = fileIo.readSync(input.fd, buf);
        if (n <= 0) {
          break;
        }
        fileIo.writeSync(out.fd, buf.slice(0, n));
      }
    } finally {
      fileIo.closeSync(input.fd);
      fileIo.closeSync(out.fd);
    }
  }

  /** 递归删除目录及其中所有文件（鸿蒙 rmdirSync 不支持 recursive，必须手动遍历） */
  private static async deleteDirRecursive(dir: string): Promise<void> {
    try {
      const names: string[] = await fileIo.listFile(dir);
      for (const name of names) {
        try {
          fileIo.unlinkSync(`${dir}/${name}`);
        } catch (e) {
          Logger.warn(TAG, `删除缓存文件失败 ${name}: ${JSON.stringify(e)}`);
        }
      }
      fileIo.rmdirSync(dir);
    } catch (e) {
      // 目录不存在属于正常
    }
  }

  private static ensureDir(path: string): void {
    try {
      fileIo.mkdirSync(path, true);
    } catch (e) {
      // 已存在
    }
  }

  private static exists(path: string): boolean {
    try {
      fileIo.accessSync(path);
      return true;
    } catch (e) {
      return false;
    }
  }

  private static fileSize(path: string): number {
    try {
      return fileIo.statSync(path).size;
    } catch (e) {
      return 0;
    }
  }

  private static readText(path: string): string {
    try {
      const f = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      let content: string = '';
      try {
        const buf: ArrayBuffer = new ArrayBuffer(4096);
        while (true) {
          const n: number = fileIo.readSync(f.fd, buf);
          if (n <= 0) {
            break;
          }
          const bytes: Uint8Array = new Uint8Array(buf.slice(0, n));
          for (let i: number = 0; i < bytes.length; i++) {
            content += String.fromCharCode(bytes[i]);
          }
        }
      } finally {
        fileIo.closeSync(f.fd);
      }
      return content;
    } catch (e) {
      return '';
    }
  }

  private static writeText(path: string, text: string): void {
    const f = fileIo.openSync(path, fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      fileIo.writeSync(f.fd, text);
    } finally {
      fileIo.closeSync(f.fd);
    }
  }
}
