import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Logger } from '../common/Logger';

/**
 * 云盘 HTTP 封装（对应 Kotlin 各 *Api 的 OkHttp 公共部分）。
 * 统一超时/UA 策略与 JSON 解析辅助（jObj/jArr/jStr/jNum/jBool），
 * 业务层只关心字段名，不再各自防御性取值。
 */

const TAG: string = 'CloudHttp';
const TIMEOUT_MS: number = 20000;
/** 响应体上限：API 响应都是小 JSON，超限视为异常（防错误页/大文件误入） */
const MAX_BODY_BYTES: number = 4 * 1024 * 1024;

export interface CloudHttpResult {
  code: number;
  body: string;
  headers: Record<string, string>;
}

export class CloudHttp {
  /**
   * 同步语义的 HTTP 请求（内部异步）。
   * @param method GET / POST
   * @param url 完整地址
   * @param headers 请求头
   * @param body POST body（可选）
   */
  static request(method: string, url: string, headers: Record<string, string>,
    body?: string): Promise<CloudHttpResult> {
    return new Promise<CloudHttpResult>((resolve: (r: CloudHttpResult) => void,
      reject: (e: Object) => void): void => {
      const request: http.HttpRequest = http.createHttp();
      const options: http.HttpRequestOptions = {
        method: method.toUpperCase() === 'POST' ? http.RequestMethod.POST : http.RequestMethod.GET,
        header: headers,
        expectDataType: http.HttpDataType.STRING,
        readTimeout: TIMEOUT_MS,
        connectTimeout: TIMEOUT_MS,
        usingCache: false,
      };
      if (body !== undefined && options.method === http.RequestMethod.POST) {
        options.extraData = body;
      }
      request.request(url, options).then((resp: http.HttpResponse): void => {
        request.destroy();
        const rawBody: Object = resp.result ?? '';
        const text: string = typeof rawBody === 'string' ? rawBody as string : JSON.stringify(rawBody);
        if (text.length > MAX_BODY_BYTES) {
          const err: Error = new Error(`响应体超限 ${text.length}`);
          reject(err);
          return;
        }
        const result: CloudHttpResult = {
          code: resp.responseCode,
          body: text,
          headers: CloudHttp.flattenHeaders(resp.header),
        };
        resolve(result);
      }).catch((e: BusinessError): void => {
        request.destroy();
        Logger.warn(TAG, `请求失败 ${method} code=${e.code} msg=${e.message}`);
        reject(new Error(`网络请求失败 code=${e.code} ${e.message}`));
      });
    });
  }

  /** GET 并解析 JSON（非 2xx 或解析失败抛错） */
  static async getJson(url: string, headers: Record<string, string>): Promise<Record<string, Object>> {
    const resp: CloudHttpResult = await CloudHttp.request('GET', url, headers);
    return CloudHttp.parseJson(resp);
  }

  /** POST 并解析 JSON（非 2xx 或解析失败抛错） */
  static async postJson(url: string, body: string, headers: Record<string, string>): Promise<Record<string, Object>> {
    const resp: CloudHttpResult = await CloudHttp.request('POST', url, headers, body);
    return CloudHttp.parseJson(resp);
  }

  private static parseJson(resp: CloudHttpResult): Record<string, Object> {
    if (resp.code < 200 || resp.code >= 400) {
      throw new Error(`HTTP ${resp.code}：${resp.body.substring(0, 200)}`);
    }
    const parsed: Object = JSON.parse(resp.body) as Object;
    return parsed as Record<string, Object>;
  }

  /** 响应头扁平化（多值头合并保留原值；Set-Cookie 可能是数组，保留原始形态由 mergeSetCookie 处理） */
  private static flattenHeaders(header: Object): Record<string, string> {
    const out: Record<string, string> = {};
    try {
      const src: Record<string, Object> = header as Record<string, Object>;
      for (const key of Object.keys(src)) {
        const v: Object = src[key];
        if (typeof v === 'string') {
          out[key] = v;
        } else if (Array.isArray(v)) {
          const arr: Object[] = v as Object[];
          const strs: string[] = [];
          for (const item of arr) {
            if (typeof item === 'string') {
              strs.push(item);
            }
          }
          out[key] = strs.join(', ');
        }
      }
    } catch (e) {
      // 头解析失败返回空
    }
    return out;
  }

  /**
   * 合并响应 Set-Cookie 到现有 Cookie 串（同名字段新值覆盖旧值）。
   * 无需合并返回 null。
   */
  static mergeSetCookie(cookie: string, respHeaders: Record<string, string>): string | null {
    const raw: string = respHeaders['set-cookie'] ?? respHeaders['Set-Cookie'] ?? '';
    if (raw.length === 0) {
      return null;
    }
    // 平台返回可能为逗号分隔多段（HTTP 日期里也有逗号，按 "name=value;" 边界保守切分）
    const segments: string[] = [];
    let current: string = '';
    for (let i: number = 0; i < raw.length; i++) {
      const ch: string = raw[i];
      current += ch;
      if (ch === ';') {
        segments.push(current);
        current = '';
      }
    }
    if (current.length > 0) {
      segments.push(current);
    }
    // 现有 Cookie 按名索引
    const map: Map<string, string> = new Map<string, string>();
    if (cookie.length > 0) {
      const pairs: string[] = cookie.split(';');
      for (const pair of pairs) {
        const p: string = pair.trim();
        const eq: number = p.indexOf('=');
        if (eq > 0) {
          map.set(p.substring(0, eq), p.substring(eq + 1));
        }
      }
    }
    let mergedAny: boolean = false;
    for (const seg of segments) {
      const pair: string = seg.split(';')[0].trim();
      const eq: number = pair.indexOf('=');
      if (eq <= 0) {
        continue;
      }
      const name: string = pair.substring(0, eq);
      const value: string = pair.substring(eq + 1);
      if (value.length === 0 || value.toLowerCase() === 'deleted') {
        continue;
      }
      map.set(name, value);
      mergedAny = true;
    }
    if (!mergedAny) {
      return null;
    }
    const parts: string[] = [];
    for (const key of map.keys()) {
      parts.push(`${key}=${map.get(key) ?? ''}`);
    }
    return parts.join('; ');
  }
}

// ---------------- JSON 取值辅助（业务层统一入口） ----------------

/** 安全取对象字段；非对象返回 undefined */
export function jObj(v: Object | undefined): Record<string, Object> | undefined {
  if (v === undefined || v === null) {
    return undefined;
  }
  if (typeof v === 'object' && !Array.isArray(v)) {
    return v as Record<string, Object>;
  }
  return undefined;
}

/** 安全取数组字段；非数组返回空数组 */
export function jArr(v: Object | undefined): Array<Object> {
  if (v === undefined || v === null) {
    return [];
  }
  if (Array.isArray(v)) {
    return v as Array<Object>;
  }
  return [];
}

/** 安全取字符串字段；缺失/非字符串返回 '' */
export function jStr(v: Record<string, Object> | undefined, key: string): string {
  if (!v) {
    return '';
  }
  const raw: Object | undefined = v[key];
  if (raw === undefined || raw === null) {
    return '';
  }
  if (typeof raw === 'string') {
    return raw;
  }
  if (typeof raw === 'number' || typeof raw === 'boolean') {
    return String(raw);
  }
  return '';
}

/** 安全取数字字段；缺失/非数值返回 0 */
export function jNum(v: Record<string, Object> | undefined, key: string): number {
  if (!v) {
    return 0;
  }
  const raw: Object | undefined = v[key];
  if (typeof raw === 'number') {
    return raw;
  }
  if (typeof raw === 'string') {
    const n: number = Number(raw);
    return Number.isFinite(n) ? n : 0;
  }
  return 0;
}

/** 安全取布尔字段；兼容 true/1/'1'；其余 false */
export function jBool(v: Record<string, Object> | undefined, key: string): boolean {
  if (!v) {
    return false;
  }
  const raw: Object | undefined = v[key];
  if (typeof raw === 'boolean') {
    return raw;
  }
  if (typeof raw === 'number') {
    return raw === 1;
  }
  if (typeof raw === 'string') {
    return raw === '1' || raw.toLowerCase() === 'true';
  }
  return false;
}
