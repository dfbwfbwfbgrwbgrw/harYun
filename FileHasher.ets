import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { fileIo } from '@kit.CoreFileKit';
import { Logger } from './Logger';

const TAG: string = 'FileHasher';

/**
 * 文件摘要工具（用 @kit.CryptoArchitectureKit 实现，对应原 Kotlin 的 SHA-256 校验开关）。
 * 分块 update，绝不把整文件读入内存，可用于 GB 级大文件。
 */
export class FileHasher {
  /**
   * 计算文件的 SHA-256 十六进制摘要。
   * @param path 文件绝对路径
   * @returns 64 位小写十六进制字符串；失败返回空串
   */
  static async sha256File(path: string): Promise<string> {
    let f: fileIo.File | undefined = undefined;
    try {
      const hash = cryptoFramework.createHash('SHA256');
      f = fileIo.openSync(path, fileIo.OpenMode.READ_ONLY);
      const buf: ArrayBuffer = new ArrayBuffer(256 * 1024);
      while (true) {
        const n: number = fileIo.readSync(f.fd, buf);
        if (n <= 0) {
          break;
        }
        await hash.update({ data: new Uint8Array(buf.slice(0, n)) });
      }
      const digest = await hash.digest();
      return FileHasher.toHex(digest.data);
    } catch (e) {
      Logger.warn(TAG, `SHA-256 计算失败 ${JSON.stringify(e)}`);
      return '';
    } finally {
      if (f) {
        try {
          fileIo.closeSync(f.fd);
        } catch (e) {
          Logger.warn(TAG, `关闭文件失败 ${JSON.stringify(e)}`);
        }
      }
    }
  }

  /** 计算 ArrayBuffer 的 SHA-256（用于 ETag/Content-MD5 等短数据比对） */
  static async sha256Buffer(buf: ArrayBuffer): Promise<string> {
    try {
      const hash = cryptoFramework.createHash('SHA256');
      await hash.update({ data: new Uint8Array(buf) });
      const digest = await hash.digest();
      return FileHasher.toHex(digest.data);
    } catch (e) {
      Logger.warn(TAG, `摘要计算失败 ${JSON.stringify(e)}`);
      return '';
    }
  }

  private static toHex(bytes: Uint8Array): string {
    let out: string = '';
    for (let i: number = 0; i < bytes.length; i++) {
      const h: string = bytes[i].toString(16);
      out += h.length === 1 ? `0${h}` : h;
    }
    return out;
  }
}
