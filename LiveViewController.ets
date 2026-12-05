import { common, Want, wantAgent, WantAgent } from '@kit.AbilityKit';
import { liveViewManager } from '@kit.LiveViewKit';
import { notificationManager } from '@kit.NotificationKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Logger } from '../common/Logger';
import { SettingsRepository } from '../data/prefs/SettingsRepository';

/**
 * 实况窗控制器（对应 Kotlin DownloadService 里 Android 16 流体云 / ProgressStyle 的部分）。
 *
 * 两条通道：
 * ① LiveView Kit（liveViewManager）：真正的「实况窗」，状态栏胶囊 + 锁屏/通知中心卡片，
 *    用 event='PROGRESS' + subEvent='DOWNLOAD'（进度类型·文件下载，API 26+），
 *    扩展区 LAYOUT_TYPE_PROGRESS 显示百分比进度条，胶囊 CAPSULE_TYPE_PROGRESS 显示进度。
 * ② 系统实况通知（NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW + downloadTemplate + typeCode=8）：
 *    DATA_TRANSFER 长时任务要求「进度更新的通知类型必须为实况窗」，用长时任务返回的
 *    notificationId 发布，二者结合才是完整的「后台下载 + 实况窗」。
 *
 * ★ 前置：用户在 设置 > 应用和元服务 > 云析 > 实况窗 打开开关；PROGRESS 场景需在 AGC 申请权益。
 * ★ 频度：实况窗更新有每秒次数上限，下载进度按 1 秒节流；sequence 必须单调递增。
 */
export class LiveViewController {
  private static readonly TAG: string = 'LiveView';
  private context: common.Context;
  private view: liveViewManager.LiveView | undefined = undefined;
  private sequence: number = 0;
  private liveViewId: number = -1;
  private notificationId: number = -1;
  private enabled: boolean = false;   // LiveView Kit 通道是否可用
  private lastPublishMs: number = 0;
  private clickAgent: WantAgent | undefined = undefined;

  constructor(context: common.Context) {
    this.context = context;
  }

  /** 初始化：校验实况窗开关，构建点击跳转 agent */
  async init(notificationId: number): Promise<void> {
    this.notificationId = notificationId;
    // ★ 双开关：应用内设置关闭时不启用 LiveView Kit 通道（系统实况通知仍保留以满足长时任务要求）
    const settings: SettingsRepository = new SettingsRepository();
    await settings.init(this.context);
    const appEnabled: boolean = await settings.isLiveViewEnabled();
    try {
      this.enabled = appEnabled && await liveViewManager.isLiveViewEnabled();
    } catch (e) {
      this.enabled = false;
      Logger.warn(LiveViewController.TAG, `实况窗开关查询失败 ${JSON.stringify(e)}`);
    }
    try {
      const info: wantAgent.WantAgentInfo = {
        wants: [
          {
            bundleName: this.context.applicationInfo.name,
            abilityName: 'EntryAbility',
            // ★ 点击实况窗/通知直达下载页
            parameters: { nav: 'downloads' },
          } as Want,
        ],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG],
      };
      this.clickAgent = await wantAgent.getWantAgent(info);
    } catch (e) {
      Logger.warn(LiveViewController.TAG, `构建点击动作失败 ${JSON.stringify(e)}`);
    }
    Logger.info(LiveViewController.TAG, `初始化 enabled=${this.enabled} notificationId=${notificationId}`);
  }

  /** 绑定当前任务的实况窗 id（每个下载任务一个实况窗） */
  bindTask(taskId: number, id: number): void {
    this.liveViewId = id;
    this.sequence = 0;
    this.view = undefined;
  }

  /**
   * 创建实况窗：下载开始时调用一次。
   * @param fileName 文件名
   * @param speedText 速度文案（如 "12.3 MB/s"）
   */
  async start(fileName: string, speedText: string): Promise<void> {
    // 通道②：系统实况通知，DATA_TRANSFER 长时任务要求用实况窗类型更新进度
    await this.publishSystemLiveView(fileName, 0, speedText, false);
    if (!this.enabled || !this.clickAgent) {
      return;
    }
    try {
      this.sequence = 1;
      this.view = this.buildView(fileName, 0, speedText, 0);
      const result: liveViewManager.LiveViewResult = await liveViewManager.startLiveView(this.view);
      Logger.info(LiveViewController.TAG, `startLiveView result=${JSON.stringify(result)}`);
    } catch (e) {
      const err: BusinessError = e as BusinessError;
      Logger.warn(LiveViewController.TAG,
        `startLiveView 失败 code=${err.code} msg=${err.message}（检查 PROGRESS 场景权益）`);
      this.enabled = false;
    }
  }

  /**
   * 更新实况窗：下载进度回调里按 1 秒节流调用。
   * @param percent 百分比 0..100
   * @param speedText 速度文案
   * @param remainText 剩余时间文案
   */
  async update(fileName: string, percent: number, speedText: string, remainText: string,
    force: boolean = false): Promise<void> {
    const now: number = Date.now();
    if (!force && now - this.lastPublishMs < 1000) {
      return;
    }
    this.lastPublishMs = now;
    await this.publishSystemLiveView(fileName, percent, speedText, false);

    if (!this.enabled || !this.view) {
      return;
    }
    try {
      this.sequence += 1;
      this.view = this.buildView(fileName, percent, speedText, this.sequence);
      await liveViewManager.updateLiveView(this.view);
    } catch (e) {
      const err: BusinessError = e as BusinessError;
      Logger.warn(LiveViewController.TAG, `updateLiveView 失败 code=${err.code} msg=${err.message}`);
    }
  }

  /** 结束实况窗：先显示终态（完成/失败），keepTime 让卡片在通知中心短暂停留 */
  async stop(fileName: string, success: boolean, error: string): Promise<void> {
    await this.publishSystemLiveView(fileName, success ? 100 : 0,
      success ? '下载完成' : `失败：${error}`, true);
    if (!this.enabled || !this.view) {
      return;
    }
    try {
      this.sequence += 1;
      const title: string = success ? '下载完成' : '下载失败';
      const view: liveViewManager.LiveView = this.buildView(fileName, success ? 100 : 0, title, this.sequence);
      view.liveViewData.primary.title = title;
      view.liveViewData.primary.content = [{ text: success ? fileName : `${fileName} · ${error}` }];
      await liveViewManager.stopLiveView(view);
      Logger.info(LiveViewController.TAG, 'stopLiveView 完成');
    } catch (e) {
      const err: BusinessError = e as BusinessError;
      Logger.warn(LiveViewController.TAG, `stopLiveView 失败 code=${err.code} msg=${err.message}`);
    }
    this.view = undefined;
  }

  /** 构建 LiveView Kit 实况窗对象（进度可视化模板 + 进度胶囊） */
  private buildView(fileName: string, percent: number, status: string, sequence: number): liveViewManager.LiveView {
    const p: number = Math.max(0, Math.min(100, Math.round(percent)));
    const layoutData: liveViewManager.ProgressLayout = {
      layoutType: liveViewManager.LayoutType.LAYOUT_TYPE_PROGRESS,
      progress: p,
      color: '#FF0A59F7',
      backgroundColor: '#190A59F7',
    };
    const capsule: liveViewManager.ProgressCapsule = {
      type: liveViewManager.CapsuleType.CAPSULE_TYPE_PROGRESS,
      status: 1,
      icon: 'yunx_capsule.png',
      backgroundColor: '#FF0A59F7',
      progress: p,
      max: 100,
      indeterminate: false,
      content: status,
    };
    const view: liveViewManager.LiveView = {
      id: this.liveViewId,
      event: 'PROGRESS',
      subEvent: 'DOWNLOAD',
      sequence: sequence,
      isMute: true,
      liveViewData: {
        primary: {
          title: p >= 100 ? '下载完成' : '云析高速下载中',
          content: [
            { text: fileName.length > 18 ? `${fileName.substring(0, 18)}…` : fileName },
            { text: `  ${status}` },
          ],
          keepTime: 0,
          clickAction: this.clickAgent,
          layoutData: layoutData,
        },
        capsule: capsule,
      },
    };
    return view;
  }

  /** 系统实况窗通知（DATA_TRANSFER 长时任务的进度通知，必须是实况窗类型） */
  private async publishSystemLiveView(fileName: string, percent: number, status: string,
    terminal: boolean): Promise<void> {
    if (this.notificationId < 0) {
      return;
    }
    const template: notificationManager.NotificationTemplate = {
      name: 'downloadTemplate',
      data: {
        title: `文件下载：${fileName}`,
        fileName: fileName,
        progressValue: Math.max(0, Math.min(100, Math.round(percent))),
      },
    };
    const request: notificationManager.NotificationRequest = {
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
        systemLiveView: {
          typeCode: 8, // 数据传输(dataTransfer) 类型，当前仅支持此值
          title: terminal ? (percent >= 100 ? '下载完成' : '下载失败') : '云析高速下载',
          text: status,
        },
      },
      id: this.notificationId,
      notificationSlotType: notificationManager.SlotType.LIVE_VIEW,
      template: template,
    };
    if (this.clickAgent) {
      request.wantAgent = this.clickAgent;
    }
    try {
      await notificationManager.publish(request);
    } catch (e) {
      Logger.warn(LiveViewController.TAG, `publish 实况通知失败 ${JSON.stringify(e)}`);
    }
  }
}
