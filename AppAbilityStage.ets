import { AbilityStage, Configuration } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { errorManager } from '@kit.BasicServicesKit';
import { GlobalContext } from '../common/GlobalContext';
import { EventBus } from '../common/EventBus';
import { NetworkMonitor } from '../common/NetworkMonitor';
import { Logger } from '../common/Logger';

const DOMAIN: number = 0x5A17;
const TAG: string = 'AppStage';

/**
 * 应用级 AbilityStage（应用框架入口）。
 * 职责：
 * 1. 保存 Application 级上下文（供后台单例使用，避免持有已销毁的 UIAbility ctx）
 * 2. 初始化全局事件总线与网络监听
 * 3. 注册 JS 崩溃捕获：记录到 hilog，便于定位后台下载时的异常
 *
 * 需在 module.json5 里声明 "srcEntry": "./ets/entryability/AppAbilityStage.ets"
 */
export default class AppAbilityStage extends AbilityStage {
  private errorObserver: errorManager.ErrorObserver | undefined = undefined;

  onCreate(): void {
    hilog.info(DOMAIN, TAG, 'AbilityStage onCreate');
    GlobalContext.setAppContext(this.context);
    EventBus.init();
    NetworkMonitor.getInstance().refresh().catch((): void => {});
    this.registerCrashHandler();
  }

  onConfigurationUpdate(config: Configuration): void {
    Logger.debug(TAG, `配置变化 ${JSON.stringify(config)}`);
  }

  onDestroy(): void {
    Logger.info(TAG, 'AbilityStage onDestroy');
    NetworkMonitor.getInstance().shutdown();
    if (this.errorObserver) {
      try {
        errorManager.off('error', this.errorObserver);
        errorManager.off('unhandledrejection', this.errorObserver);
      } catch (e) {
        // ignore
      }
      this.errorObserver = undefined;
    }
  }

  /** 注册 JS 异常与未处理 Promise 拒绝捕获 */
  private registerCrashHandler(): void {
    try {
      this.errorObserver = {
        onError: (err: errorManager.ErrorData): void => {
          Logger.error(TAG, `JS 异常 ${err.name}: ${err.message}`);
        },
        onUnhandledRejection: (data: errorManager.RejectionData): void => {
          Logger.error(TAG, `未处理 Promise 拒绝 ${JSON.stringify(data.reason)}`);
        },
      } as errorManager.ErrorObserver;
      errorManager.on('error', this.errorObserver);
      errorManager.on('unhandledrejection', this.errorObserver);
      Logger.info(TAG, '崩溃捕获已注册');
    } catch (e) {
      Logger.warn(TAG, `注册崩溃捕获失败 ${JSON.stringify(e)}`);
    }
  }
}
