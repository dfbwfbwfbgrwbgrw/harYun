import { http } from '@kit.NetworkKit';
import { fileIo } from '@kit.CoreFileKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { HttpRangePolicy } from './HttpRangePolicy';
import { Logger, redactUrl } from '../common/Logger';

/** 单次分片请求结果（对应 Kotlin ChunkResult 三态 + 抢占） */
export enum ChunkOutcome {
  OK = 0,
  RANGE_IGNORED = 1,   // 服务器忽略 Range 返回 200，上层回退单流
  FAILED = 2,
  PREEMPTED = 3,       // 慢连接抢占：已写字节保留，换新连接续传
}

export interface ChunkResult {
  outcome: ChunkOutcome;
  written: number;
  error: string;
}

/** 慢连接抢占标志（看门狗置位，下载循环检查） */
export class PreemptFlag {
  value: boolean = false;
}

/** 分片请求参数 */
export interface ChunkParams {
  url: string;
  headers: Record<string, string>;
  /** 本次请求绝对起点（已含断点续传偏移） */
  from: number;
  /** 本次请求绝对终点（闭区间）；unknownTotal 时忽略 */
  end: number;
  /** 总大小未知（流式/HLS）时使用 bytes=from- */
  unknownTotal: boolean;
  /** 分片缓存文件绝对路径 */
  partPath: string;
  /** 写入文件的偏移（= 已存在的字节数） */
  partOffset: number;
  /** 预期写入字节数；-1 表示未知 */
  expected: number;
  preempt: PreemptFlag | undefined;
  /** 任务取消标志（暂停/删除时置位）：★ 第2轮修复，确保能中断当前请求 */
  cancel?: PreemptFlag;
  /** 收到字节回调（用于速度统计） */
  onBytes: (bytes: number) => void;
}

const TAG: string = 'ChunkDL';
const BUFFER_SIZE: number = 64 * 1024;

/**
 * 单分片 Range 下载器（移植自 Kotlin ChunkDownloader）。
 * 用 requestInStream 流式接收，边收边写分片文件；HTTP/1.1 语义由 CDN 决定，
 * 每路 64KB 读缓冲 + TCP 背压，不额外囤积整块响应体。
 */
export class ChunkDownloader {
  /** 探测总大小：优先 Range 0-0（206 + Content-Range），失败退回 HEAD 的 Content-Length */
  static async getTotalSize(url: string, headers: Record<string, string>): Promise<number> {
    const sized: number = await ChunkDownloader.probeSize(url, headers, true);
    if (sized > 0) {
      return sized;
    }
    return ChunkDownloader.probeSize(url, headers, false);
  }

  /**
   * 探测文件大小。
   * ★ 最后轮修复 OOM：withRange=true 分支原用「非流式 GET + STRING + Range 0-0」，
   *   若服务器忽略 Range 返回 200 整文件，会把整个文件载入内存。改为流式 GET，
   *   收到响应头即解析 Content-Range 并销毁请求，绝不接收响应体。
   *   withRange=false 用 HEAD 只读 Content-Length（无 body，天然安全）。
   */
  private static probeSize(url: string, headers: Record<string, string>, withRange: boolean): Promise<number> {
    return withRange
      ? ChunkDownloader.probeSizeByStream(url, headers)
      : ChunkDownloader.probeSizeByHead(url, headers);
  }

  /** HEAD 探测：只读 Content-Length，无响应体 */
  private static probeSizeByHead(url: string, headers: Record<string, string>): Promise<number> {
    return new Promise<number>((resolve: (v: number) => void): void => {
      const request: http.HttpRequest = http.createHttp();
      const header: Record<string, string> = { ...headers };
      header['Accept'] = '*/*';
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.HEAD,
        header: header,
        expectDataType: http.HttpDataType.STRING,
        readTimeout: 30000,
        usingCache: false,
      };
      request.request(url, options, (err: BusinessError, data: http.HttpResponse): void => {
        let result: number = 0;
        try {
          if (!err && data.responseCode >= 200 && data.responseCode < 300) {
            const respHeader: Record<string, string> = data.header as Record<string, string>;
            const len: string = ChunkDownloader.headerValue(respHeader, 'content-length');
            const n: number = Number(len);
            result = isFinite(n) && n > 0 ? n : 0;
          }
        } catch (e) {
          Logger.warn(TAG, `HEAD 探测大小异常 ${JSON.stringify(e)}`);
        } finally {
          request.destroy();
        }
        resolve(result);
      });
    });
  }

  /** 流式 Range 探测：收到响应头即解析 Content-Range 并销毁，绝不缓存响应体 */
  private static probeSizeByStream(url: string, headers: Record<string, string>): Promise<number> {
    return new Promise<number>((resolve: (v: number) => void): void => {
      const request: http.HttpRequest = http.createHttp();
      const header: Record<string, string> = { ...headers };
      header['Range'] = 'bytes=0-0';
      header['Accept'] = '*/*';
      let settled: boolean = false;
      let responseCode: number = -1;
      let respHeaders: Record<string, string> = {};
      let codeReceived: boolean = false;
      let headerReceived: boolean = false;

      const settle = (): void => {
        if (settled || !codeReceived || !headerReceived) {
          return;
        }
        settled = true;
        try {
          request.off('headersReceive');
          request.off('dataReceive');
          request.off('dataEnd');
          request.destroy();
        } catch (e) {
          // ignore
        }
        let result: number = 0;
        try {
          if (responseCode === 206) {
            const info = HttpRangePolicy.parse(ChunkDownloader.headerValue(respHeaders, 'content-range'));
            result = info && info.total > 0 ? info.total : 0;
          }
          // 200（Range 被忽略）：返回 0，由 getTotalSize 降级 HEAD，避免读入整文件
        } catch (e) {
          Logger.warn(TAG, `解析 Content-Range 异常 ${JSON.stringify(e)}`);
        }
        resolve(result);
      };

      request.on('headersReceive', (h: Object): void => {
        respHeaders = h as Record<string, string>;
        headerReceived = true;
        settle();
      });
      // 收到首个数据块立即结束（仅需响应头；同时兜底 headersReceive 未触发）
      request.on('dataReceive', (): void => {
        headerReceived = true;
        settle();
      });
      request.on('dataEnd', (): void => {
        headerReceived = true;
        settle();
      });

      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        header: header,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        readTimeout: 30000,
        usingCache: false,
      };
      request.requestInStream(url, options, (err: BusinessError, code: number): void => {
        if (err) {
          if (!settled) {
            settled = true;
            try {
              request.destroy();
            } catch (e) {
              // ignore
            }
            resolve(0);
          }
          return;
        }
        responseCode = code;
        codeReceived = true;
        settle();
      });
    });
  }

  /** 下载单个分片（含重试与抢占支持由上层 runWorker 负责；这里只做一次请求） */
  static downloadChunkOnce(params: ChunkParams): Promise<ChunkResult> {
    return new Promise<ChunkResult>((resolve: (r: ChunkResult) => void): void => {
      let settled: boolean = false;
      let responseCode: number = -1;
      let codeReceived: boolean = false;
      let dataEnded: boolean = false;
      let written: number = 0;
      let errorMsg: string = '';
      let contentRange: string = '';
      let fileHandle: fileIo.File | undefined = undefined;
      let fd: number = -1;

      try {
        fileHandle = fileIo.openSync(params.partPath,
          fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE);
        fd = fileHandle.fd;
      } catch (e) {
        resolve({ outcome: ChunkOutcome.FAILED, written: 0, error: `打开分片文件失败: ${JSON.stringify(e)}` });
        return;
      }

      const request: http.HttpRequest = http.createHttp();
      // ★ 修复慢连接抢占失效：卡住的连接不产生 dataReceive，抢占标志原本永远不会被检查。
      //   增加 200ms 轮询定时器，独立检查抢占标志，确保「假死」连接也能被切断续传。
      let preemptTimer: number = -1;
      const cleanup = (): void => {
        if (preemptTimer >= 0) {
          clearInterval(preemptTimer);
          preemptTimer = -1;
        }
        request.off('dataReceive');
        request.off('dataEnd');
        request.off('headersReceive');
        request.destroy();
        try {
          fileIo.closeSync(fd);
        } catch (e) {
          Logger.warn(TAG, `关闭分片文件异常 ${JSON.stringify(e)}`);
        }
      };

      const forceSettle = (outcome: ChunkOutcome, error: string): void => {
        if (settled) {
          return;
        }
        settled = true;
        cleanup();
        resolve({ outcome: outcome, written: written, error: error });
      };

      preemptTimer = setInterval((): void => {
        if (params.preempt && params.preempt.value) {
          forceSettle(ChunkOutcome.PREEMPTED, '');
        } else if (params.cancel && params.cancel.value) {
          // ★ 暂停/删除时立即中断，避免取消后仍持续写盘
          forceSettle(ChunkOutcome.PREEMPTED, 'cancelled');
        }
      }, 200);

      const trySettle = (): void => {
        if (settled || !codeReceived || !dataEnded) {
          return;
        }
        settled = true;
        let outcome: ChunkOutcome = ChunkOutcome.FAILED;
        let error: string = '';
        if (errorMsg.length > 0) {
          error = errorMsg;
        } else if (responseCode === 206) {
          // ★ 第2轮修复：校验 Content-Range 起点与本次请求一致，防止 CDN 串片
          //   （返回了错误区间的数据会被写到错误偏移，长度校验却发现不了）。
          const info = HttpRangePolicy.parse(contentRange);
          if (info && info.start !== params.from) {
            outcome = ChunkOutcome.FAILED;
            error = `Content-Range 起点不符 期望${params.from} 实得${info.start}（疑似串片）`;
          } else if (params.expected > 0 && written !== params.expected) {
            outcome = ChunkOutcome.FAILED;
            error = `分片写入不足 ${written}/${params.expected}`;
          } else {
            outcome = ChunkOutcome.OK;
          }
        } else if (responseCode === 200) {
          // 服务器忽略 Range：把本次写入回滚（单流回退会清空该文件重写）
          outcome = ChunkOutcome.RANGE_IGNORED;
          try {
            fileIo.truncateSync(params.partPath, params.partOffset);
          } catch (e) {
            Logger.warn(TAG, `回滚分片失败 ${JSON.stringify(e)}`);
          }
          written = 0;
        } else {
          error = `非预期状态码 ${responseCode}`;
        }
        cleanup();
        resolve({ outcome: outcome, written: written, error: error });
      };

      request.on('headersReceive', (header: Object): void => {
        const h: Record<string, string> = header as Record<string, string>;
        // ★ 记录 Content-Range 用于串片校验（起点必须与请求区间一致）
        contentRange = ChunkDownloader.headerValue(h, 'content-range');
        const ct: string = ChunkDownloader.headerValue(h, 'content-type');
        if (ct.toLowerCase().includes('text/html')) {
          errorMsg = '返回 text/html（疑似广告/错误页）';
        }
      });

      request.on('dataReceive', (data: ArrayBuffer): void => {
        if (settled) {
          return;
        }
        if (params.preempt && params.preempt.value) {
          forceSettle(ChunkOutcome.PREEMPTED, '');
          return;
        }
        if (params.cancel && params.cancel.value) {
          forceSettle(ChunkOutcome.PREEMPTED, 'cancelled');
          return;
        }
        let allow: number = data.byteLength;
        if (params.expected > 0) {
          allow = Math.min(allow, params.expected - written);
        }
        if (allow <= 0) {
          return;
        }
        try {
          const slice: ArrayBuffer = allow === data.byteLength ? data : data.slice(0, allow);
          fileIo.writeSync(fd, slice, { offset: params.partOffset + written });
          written += allow;
          params.onBytes(allow);
        } catch (e) {
          forceSettle(ChunkOutcome.FAILED, `写盘异常 ${JSON.stringify(e)}`);
        }
      });

      request.on('dataEnd', (): void => {
        dataEnded = true;
        trySettle();
      });

      const header: Record<string, string> = { ...params.headers };
      header['Range'] = HttpRangePolicy.header(params.from, params.end, params.unknownTotal);
      header['Accept'] = '*/*';
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        header: header,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        readTimeout: 0,      // 长时间下载不因单次读超时中断
        usingCache: false,
      };

      request.requestInStream(params.url, options, (err: BusinessError, code: number): void => {
        codeReceived = true;
        if (err) {
          errorMsg = `网络异常 code=${err.code} ${err.message}`;
          forceSettle(ChunkOutcome.FAILED, errorMsg);
          return;
        }
        // ★ 修复变量遮蔽：回调参数原名为 responseCode，遮蔽外层变量导致自赋值，
        //   外层永远为 -1 → 所有分片被误判失败。改为存入外层变量。
        responseCode = code;
        trySettle();
      });
    });
  }

  /** 单流整文件下载（回退 / 未知总大小）：边收边写，支持取消与抢占 */
  static downloadFull(params: ChunkParams, cancelFlag: PreemptFlag): Promise<ChunkResult> {
    return new Promise<ChunkResult>((resolve: (r: ChunkResult) => void): void => {
      let settled: boolean = false;
      let written: number = 0;
      let fileHandle: fileIo.File | undefined = undefined;
      let fd: number = -1;
      let cancelTimer: number = -1;
      try {
        fileHandle = fileIo.openSync(params.partPath, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE);
        fd = fileHandle.fd;
        // 完整 GET 从字节 0 开始，必须清空旧前缀，禁止"旧前缀 + 完整响应"拼接损坏
        fileIo.truncateSync(fd, 0);
      } catch (e) {
        resolve({ outcome: ChunkOutcome.FAILED, written: 0, error: `打开目标文件失败 ${JSON.stringify(e)}` });
        return;
      }
      const request: http.HttpRequest = http.createHttp();
      const cleanup = (): void => {
        if (cancelTimer >= 0) {
          clearInterval(cancelTimer);
          cancelTimer = -1;
        }
        request.off('dataReceive');
        request.off('dataEnd');
        request.destroy();
        try {
          fileIo.closeSync(fd);
        } catch (e) {
          Logger.warn(TAG, `关闭文件异常 ${JSON.stringify(e)}`);
        }
      };
      const finish = (outcome: ChunkOutcome, error: string): void => {
        if (settled) {
          return;
        }
        settled = true;
        cleanup();
        resolve({ outcome: outcome, written: written, error: error });
      };

      // ★ 最后轮修复：假死连接无 dataReceive，取消标志原本永远检查不到。
      //   200ms 独立轮询保证暂停/删除能中断单流回退请求（与分片路径一致）。
      cancelTimer = setInterval((): void => {
        if (cancelFlag.value) {
          finish(ChunkOutcome.PREEMPTED, 'cancelled');
        }
      }, 200);

      request.on('dataReceive', (data: ArrayBuffer): void => {
        if (settled) {
          return;
        }
        if (cancelFlag.value) {
          finish(ChunkOutcome.PREEMPTED, '');
          return;
        }
        let allow: number = data.byteLength;
        if (params.expected > 0) {
          allow = Math.min(allow, params.expected - written);
        }
        if (allow <= 0) {
          return;
        }
        try {
          const slice: ArrayBuffer = allow === data.byteLength ? data : data.slice(0, allow);
          fileIo.writeSync(fd, slice, { offset: written });
          written += allow;
          params.onBytes(allow);
        } catch (e) {
          finish(ChunkOutcome.FAILED, `写盘异常 ${JSON.stringify(e)}`);
        }
      });
      request.on('dataEnd', (): void => {
        // ★ 最后轮修复（S级）：原逻辑只要 written>0 就判 OK，服务器提前结束（截断响应）
        //   时会把残缺文件标记为完成。已知总大小时必须写满 expected 才算成功。
        if (params.expected > 0 && written < params.expected) {
          finish(ChunkOutcome.FAILED, `单流写入不足 ${written}/${params.expected}（疑似截断）`);
          return;
        }
        finish(written > 0 ? ChunkOutcome.OK : ChunkOutcome.FAILED, '');
      });

      const header: Record<string, string> = { ...params.headers };
      header['Accept'] = '*/*';
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        header: header,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        readTimeout: 0,
        usingCache: false,
      };
      request.requestInStream(params.url, options, (err: BusinessError, responseCode: number): void => {
        if (err) {
          finish(ChunkOutcome.FAILED, `单流请求失败 code=${err.code} ${err.message}`);
          return;
        }
        if (responseCode < 200 || responseCode >= 300) {
          finish(ChunkOutcome.FAILED, `单流状态码 ${responseCode}`);
        }
        Logger.debug(TAG, `单流开始 origin=${redactUrl(params.url)} code=${responseCode}`);
      });
    });
  }

  /** 从响应头中大小写不敏感地取值 */
  private static headerValue(headers: Record<string, string>, name: string): string {
    const keys: string[] = Object.keys(headers);
    for (const k of keys) {
      if (k.toLowerCase() === name.toLowerCase()) {
        return headers[k];
      }
    }
    return '';
  }
}
