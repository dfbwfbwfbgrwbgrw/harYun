import { fileIo } from '@kit.CoreFileKit';
import { Logger } from './Logger';

const TAG: string = 'StorageGuard';

/**
 * 存储空间守卫（用 @kit.CoreFileKit 的 statfs）。
 * 下载前预检可用空间，避免写满导致：
 * - 分片/合并写到一半失败，文件损坏；
 * - 后台长时任务因写盘异常反复重试。
 */
export class StorageGuard {
  /** 预留给系统的最小空闲空间（256MB） */
  private static readonly RESERVE_BYTES: number = 256 * 1024 * 1024;

  /**
   * 检查目录所在文件系统是否有足够可用空间。
   * @param dirPath 目标目录（用其所在文件系统）
   * @param needBytes 预计需要的字节数（文件总大小）
   * @returns null 表示空间充足；否则返回错误描述
   */
  static check(dirPath: string, needBytes: number): string | null {
    if (needBytes <= 0) {
      return null;
    }
    try {
      const stat: fileIo.Statfs = fileIo.statfsSync(dirPath);
      const avail: number = Number(stat.availBytes);
      const usable: number = avail - StorageGuard.RESERVE_BYTES;
      if (usable < needBytes) {
        return `存储空间不足：需要 ${StorageGuard.human(needBytes)}，可用 ${StorageGuard.human(Math.max(0, avail))}`;
      }
      Logger.debug(TAG, `空间预检通过 need=${StorageGuard.human(needBytes)} avail=${StorageGuard.human(avail)}`);
      return null;
    } catch (e) {
      // 预检失败不阻塞下载（部分文件系统不支持 statfs）
      Logger.warn(TAG, `空间预检不可用 ${JSON.stringify(e)}`);
      return null;
    }
  }

  private static human(bytes: number): string {
    if (bytes < 1024) {
      return `${bytes} B`;
    }
    if (bytes < 1024 * 1024) {
      return `${(bytes / 1024).toFixed(0)} KB`;
    }
    if (bytes < 1024 * 1024 * 1024) {
      return `${(bytes / 1024 / 1024).toFixed(1)} MB`;
    }
    return `${(bytes / 1024 / 1024 / 1024).toFixed(2)} GB`;
  }
}
