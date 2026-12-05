import { common, wantAgent, WantAgent, Want } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Logger } from '../common/Logger';

/**
 * 后台保活：DATA_TRANSFER 长时任务（对应 Kotlin 的 DownloadService 前台服务）。
 *
 * 为什么必须用它：鸿蒙应用退后台后进程会被挂起，普通异步下载会被冻结；
 * DATA_TRANSFER 长时任务只要持续更新进度（实况窗通知），进程就不会被挂起，
 * 且系统不会因省电策略限速——这是「长时间高速后台下载」的关键。
 *
 * ★ 数量限制：一个 UIAbility 同一时刻一个长时任务，故这里用引用计数，
 *   多个下载任务共享同一条长时任务，最后一个任务结束才释放。
 */
export class BackgroundKeepAlive {
  private static readonly TAG: string = 'KeepAlive';
  private context: common.Context;
  private refCount: number = 0;
  private running: boolean = false;
  private _notificationId: number = -1;

  constructor(context: common.Context) {
    this.context = context;
  }

  get notificationId(): number {
    return this._notificationId;
  }

  get isRunning(): boolean {
    return this.running;
  }

  /** 第一个任务申请长时任务；后续任务只加计数 */
  async acquire(): Promise<void> {
    this.refCount++;
    if (this.running) {
      return;
    }
    await this.start();
  }

  /** 最后一个任务结束时取消长时任务 */
  async release(): Promise<void> {
    this.refCount = Math.max(0, this.refCount - 1);
    if (this.refCount === 0 && this.running) {
      await this.stop();
    }
  }

  private async start(): Promise<void> {
    try {
      const bundleName: string = this.context.applicationInfo.name;
      const abilityName: string = 'EntryAbility';
      const info: wantAgent.WantAgentInfo = {
        wants: [
          {
            bundleName: bundleName,
            abilityName: abilityName,
            // ★ 通知/实况窗点击后直达下载页
            parameters: { nav: 'downloads' },
          } as Want,
        ],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
      };
      const agent: WantAgent = await wantAgent.getWantAgent(info);
      // dataTransfer：非托管形式的上传/下载（自己用 http 拉流，不交给 @ohos.request）
      const modes: string[] = ['dataTransfer'];
      const res: backgroundTaskManager.ContinuousTaskNotification =
        await backgroundTaskManager.startBackgroundRunning(this.context, modes, agent);
      this._notificationId = res.notificationId;
      this.running = true;
      Logger.info(BackgroundKeepAlive.TAG,
        `DATA_TRANSFER 长时任务已申请 notificationId=${this._notificationId}`);
    } catch (e) {
      const err: BusinessError = e as BusinessError;
      Logger.error(BackgroundKeepAlive.TAG,
        `申请长时任务失败 code=${err.code} msg=${err.message}（检查 KEEP_BACKGROUND_RUNNING 权限与 dataTransfer 声明）`);
    }
  }

  private async stop(): Promise<void> {
    try {
      await backgroundTaskManager.stopBackgroundRunning(this.context);
      Logger.info(BackgroundKeepAlive.TAG, 'DATA_TRANSFER 长时任务已取消');
    } catch (e) {
      const err: BusinessError = e as BusinessError;
      Logger.error(BackgroundKeepAlive.TAG, `取消长时任务失败 code=${err.code} msg=${err.message}`);
    } finally {
      this.running = false;
      this._notificationId = -1;
    }
  }

  /** 监听系统取消（用户划掉通知 / 系统因低速率取消），同步内部状态 */
  registerCancelCallback(callback: (info: object) => void): void {
    try {
      backgroundTaskManager.on('continuousTaskCancel', callback as (info: backgroundTaskManager.ContinuousTaskCancelInfo) => void);
    } catch (e) {
      Logger.warn(BackgroundKeepAlive.TAG, `注册取消监听失败 ${JSON.stringify(e)}`);
    }
  }

  unregisterCancelCallback(callback: (info: object) => void): void {
    try {
      backgroundTaskManager.off('continuousTaskCancel', callback as (info: backgroundTaskManager.ContinuousTaskCancelInfo) => void);
    } catch (e) {
      Logger.warn(BackgroundKeepAlive.TAG, `注销取消监听失败 ${JSON.stringify(e)}`);
    }
  }
}
