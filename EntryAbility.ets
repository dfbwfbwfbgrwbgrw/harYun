import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { emitter } from '@kit.BasicServicesKit';
import { GlobalContext } from '../common/GlobalContext';
import { EventBus } from '../common/EventBus';
import { NetworkMonitor } from '../common/NetworkMonitor';
import { DownloadManager } from '../download/DownloadManager';
import { Logger, redactUrl } from '../common/Logger';

const DOMAIN: number = 0x5A17;
const TAG: string = 'EntryAbility';

/**
 * 主 UIAbility。
 * - 初始化走 DownloadManager.initOnce（幂等，解决并发初始化竞态）
 * - 支持深链接 / 分享文本：onNewWant 收到文本后经事件总线转给解析页
 * - 后台下载由 DATA_TRANSFER 长时任务保活，onBackground 不暂停
 */
export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, 'onCreate');
    if (!GlobalContext.isReady()) {
      GlobalContext.setAppContext(this.context);
    }
    EventBus.init();
    // 幂等初始化：拿到 context 后初始化引擎；页面侧会 await ready()
    void DownloadManager.initOnce(this.context);
    void NetworkMonitor.getInstance().refresh();
    this.handleIncomingWant(want);
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, TAG, 'onNewWant');
    this.handleIncomingWant(want);
  }

  /**
   * 处理外部进入：
   * 1. 通知点击（want.parameters.nav = 'downloads'）→ 跳转下载页
   * 2. /system/text 分享文本 → 预填解析框
   */
  private handleIncomingWant(want: Want): void {
    try {
      const params: Record<string, Object> = (want.parameters ?? {}) as Record<string, Object>;
      const nav: string = String(params['nav'] ?? '');
      if (nav === 'downloads') {
        emitter.emit({ eventId: EventBus.NAV_TO_DOWNLOADS }, { data: { nav: 'downloads' } });
        Logger.info(TAG, '收到跳转到下载页请求');
      }
      // ★ 第2轮补全：系统分享文本（标准 key）——覆盖浏览器/其他 App 分享的链接文案
      const shareText: string | undefined = params['ohos.extra.param.key.share_text'] as string | undefined;
      if (shareText && shareText.length > 0) {
        AppStorage.setOrCreate('pendingShareText', shareText);
        Logger.info(TAG, `收到分享文本 ${redactUrl(shareText)}`);
        return;
      }
      // 其他平台分享链接（want.uri）
      const uri: string | undefined = want.uri;
      if (uri && (uri.startsWith('http://') || uri.startsWith('https://'))) {
        AppStorage.setOrCreate('pendingShareText', uri);
        Logger.info(TAG, `收到分享链接 ${redactUrl(uri)}`);
      }
    } catch (e) {
      Logger.warn(TAG, `处理外部进入失败 ${JSON.stringify(e)}`);
    }
  }

  onDestroy(): void {
    Logger.info(TAG, 'onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(DOMAIN, TAG, 'onWindowStageCreate');
    windowStage.loadContent('pages/Index', (err: Error): void => {
      if (err) {
        hilog.error(DOMAIN, TAG, `loadContent failed: ${JSON.stringify(err)}`);
        return;
      }
      hilog.info(DOMAIN, TAG, 'loadContent succeeded');
    });
  }

  onWindowStageDestroy(): void {
    hilog.info(DOMAIN, TAG, 'onWindowStageDestroy');
  }

  onForeground(): void {
    hilog.info(DOMAIN, TAG, 'onForeground');
    void NetworkMonitor.getInstance().refresh();
  }

  onBackground(): void {
    // 切后台：下载由 DATA_TRANSFER 长时任务保活，这里不做任何暂停
    hilog.info(DOMAIN, TAG, 'onBackground: 长时任务继续保活下载');
  }
}
