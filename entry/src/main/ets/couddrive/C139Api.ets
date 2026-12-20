import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { CloudFile, CloudDownloadLink, CloudKind, CredentialType, ProviderSpec } from './CloudTypes';
import { CloudProviderClient } from './CloudProviders';
import { CloudHttp, jObj, jArr, jStr, jNum, jBool } from './CloudHttp';

/**
 * 天翼云盘(139) API（对应 Kotlin C139Api/C139Constants 的「个人盘浏览 + 取直链」子集）。
 * 凭证为 Cookie 串，调用前从中提取 authorization=Basic... 作为 Authorization 头；
 * 个人盘管理接口为明文 JSON + Authorization + mcloud-sign（按明文 body 计算），
 * 并携带全套 x-yun-* / mcloud-* 渠道头（缺失 → 04000005 认证失败）。
 */

/** 个人盘管理 host（明文 JSON + Authorization + mcloud-sign） */
const CLOUD_BASE: string = 'https://personal-kd-njs.yun.139.com';
/** 列目录（pageCursor 翻页） */
const FILE_LIST_URL: string = CLOUD_BASE + '/hcy/file/list';
/** 取下载直链（OBS 预签名，900s 有效） */
const DOWNLOAD_URL: string = CLOUD_BASE + '/hcy/file/getDownloadUrl';
/** 根目录 fileId（与 Kotlin 列目录/移动约定一致，固定 "/"） */
const ROOT_ID: string = '/';
/** 分页大小（Kotlin pageSize 100） */
const PAGE_SIZE: number = 100;
/** 翻页封顶（Kotlin repeat(200)，防异常死循环） */
const MAX_PAGES: number = 200;

/** PC 桌面 UA（Kotlin PC_UA；API 与直链下载均要求 PC UA） */
const PC_UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
  'Chrome/120.0.0.0 Safari/537.36';
/** X-Deviceinfo（成功抓包写死，Kotlin X_DEVICEINFO） */
const X_DEVICEINFO: string =
  '||9|7.17.9|chrome|116.0.0.0|2cdaf7ada9e353c70eba99092e177991||windows 10||zh-CN|||';
/** x-yun-client-info（成功抓包写死，Kotlin X_CLIENT_INFO） */
const X_CLIENT_INFO: string =
  '||9|7.17.9|chrome|116.0.0.0|2cdaf7ada9e353c70eba99092e177991||windows 10||zh-CN|||dW5kZWZpbmVk||';

// ---------------- 内部辅助（对应 Kotlin C139Constants 提取方法 / C139Api 签名） ----------------

/** MD5 摘要 → 32 位小写十六进制 */
function md5Hex(input: string): string {
  const encoder: util.TextEncoder = new util.TextEncoder();
  const md: cryptoFramework.Md = cryptoFramework.createMd('MD5');
  const blob: cryptoFramework.DataBlob = { data: encoder.encodeInto(input) };
  md.updateSync(blob);
  const digest: Uint8Array = md.digestSync().data;
  let out: string = '';
  for (let i = 0; i < digest.length; i++) {
    out += (digest[i] & 0xff).toString(16).padStart(2, '0');
  }
  return out;
}

/** n 位字母数字随机串（crypto 随机源） */
function randomToken(len: number): string {
  const pool: string = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
  const rand: cryptoFramework.Random = cryptoFramework.createRandom();
  const bytes: Uint8Array = rand.generateRandomSync(len).data;
  let out: string = '';
  for (let i = 0; i < bytes.length; i++) {
    out += pool.charAt(bytes[i] % pool.length);
  }
  return out;
}

/** §4.2 calSign：encodeURIComponent 后单字符升序 → base64 → md5 → 拼 md5(ts:rand) → md5 → 大写 */
function calSign(bodyJson: string, ts: string, rand: string): string {
  const encoded: string = encodeURIComponent(bodyJson);
  const chars: string[] = encoded.split('');
  chars.sort((a: string, b: string): number => (a < b ? -1 : (a > b ? 1 : 0)));
  const encoder: util.TextEncoder = new util.TextEncoder();
  const b64: util.Base64Helper = new util.Base64Helper();
  const b64Str: string = b64.encodeToStringSync(encoder.encodeInto(chars.join(''))).replace(/\r?\n/g, '');
  const res: string = md5Hex(b64Str) + md5Hex(`${ts}:${rand}`);
  return md5Hex(res).toUpperCase();
}

/** 生成 mcloud-sign 头值：<ts>,<rand>,<sign>（ts 本地时间 yyyy-MM-dd HH:mm:ss，rand 16 位） */
function signHeader(bodyJson: string): string {
  const d: Date = new Date();
  const p2 = (n: number): string => `${n}`.padStart(2, '0');
  const ts: string = `${d.getFullYear()}-${p2(d.getMonth() + 1)}-${p2(d.getDate())} ` +
    `${p2(d.getHours())}:${p2(d.getMinutes())}:${p2(d.getSeconds())}`;
  const rand: string = randomToken(16);
  return `${ts},${rand},${calSign(bodyJson, ts, rand)}`;
}

/** 从 Cookie 串取字段值（分号分隔 k=v）；字段缺失或值为空返回 '' */
function cookieValue(cookie: string, key: string): string {
  const parts: string[] = cookie.split(';');
  for (const part of parts) {
    const kv: string = part.trim();
    if (kv.startsWith(`${key}=`) && kv.length > key.length + 1) {
      return kv.substring(key.length + 1);
    }
  }
  return '';
}

/** 提取 authorization（§3.5.5，形如 "Basic cGM6..."）；缺失返回 '' */
function extractAuthorization(cookie: string): string {
  return cookieValue(cookie, 'authorization');
}

/** 提取账号昵称：脱敏手机号 → base64 手机号（失败回退原值）→ Login_UserNumber（Kotlin extractAccount） */
function extractAccount(cookie: string): string {
  const simplify: string = cookieValue(cookie, 'ORCHES-I-ACCOUNT-SIMPLIFY');
  if (simplify.length > 0) {
    return simplify;
  }
  const encrypt: string = cookieValue(cookie, 'ORCHES-I-ACCOUNT-ENCRYPT');
  if (encrypt.length > 0) {
    let decoded: string = '';
    try {
      const b64: util.Base64Helper = new util.Base64Helper();
      const decoder: util.TextDecoder = util.TextDecoder.create('utf-8');
      decoded = decoder.decodeWithStream(b64.decodeSync(encrypt));
    } catch (e) {
      // base64 解码失败回退原始值（与 Kotlin runCatching ?: v 一致）
      decoded = '';
    }
    return decoded.trim().length > 0 ? decoded : encrypt;
  }
  return cookieValue(cookie, 'Login_UserNumber');
}

/** 合法登录态（Kotlin isValidCookie）：authorization 存在，或 Os_SSo_Sid + RMKEY 双字段 */
function isValidC139Cookie(cookie: string): boolean {
  if (cookie.trim().length === 0) {
    return false;
  }
  if (extractAuthorization(cookie).length > 0) {
    return true;
  }
  return cookieValue(cookie, 'Os_SSo_Sid').length > 0 && cookieValue(cookie, 'RMKEY').length > 0;
}

/** 管理接口成功判定（Kotlin checkCloud）：success（缺省 true）且 code ∈ {"0000","0"} */
function checkCloud(json: Record<string, Object>, fallback: string): void {
  const raw: Object | undefined = json['success'];
  const success: boolean = raw === undefined || raw === null || jBool(json, 'success');
  const code: string = jStr(json, 'code');
  if (success && (code === '0000' || code === '0')) {
    return;
  }
  const msg: string = jStr(json, 'message');
  throw new Error(msg.length > 0 ? `${msg}（code=${code}）` : `${fallback}（code=${code}）`);
}

// ---------------- Provider ----------------

export function makeC139Provider(): CloudProviderClient {
  /** 要求 Cookie 内含 authorization（个人盘全部接口必需；缺失即报错，Kotlin 同语义） */
  const requireAuthorization = (cookie: string): string => {
    const authorization: string = extractAuthorization(cookie);
    if (authorization.length === 0) {
      throw new Error('Cookie 缺少 authorization 字段，请登录 yun.139.com 后重新提取');
    }
    return authorization;
  };

  /**
   * 个人盘管理 POST（Kotlin cloudPost）：明文 JSON + Authorization + mcloud-sign（按明文计算）；
   * 全套 x-yun-* / mcloud-* 渠道头来自成功抓包写死，不带 Cookie。
   */
  const cloudPost = async (url: string, plainBody: string,
    authorization: string): Promise<Record<string, Object>> => {
    const headers: Record<string, string> = {
      'Authorization': authorization,
      'mcloud-sign': signHeader(plainBody),
      'x-yun-channel-source': '10000034',
      'x-yun-app-channel': '10000034',
      'x-huawei-channelSrc': '10000034',
      'mcloud-version': '7.17.9',
      'mcloud-client': '10701',
      'mcloud-channel': '1000101',
      'mcloud-route': '001',
      'x-yun-module-type': '100',
      'x-yun-api-version': 'v1',
      'x-yun-svc-type': '1',
      'x-SvcType': '1',
      'caller': 'web',
      'x-inner-ntwk': '2',
      'CMS-DEVICE': 'default',
      'x-m4c-src': '10002',
      'x-m4c-caller': 'PC',
      'X-Deviceinfo': X_DEVICEINFO,
      'x-yun-client-info': X_CLIENT_INFO,
      'INNER-HCY-ROUTER-HTTPS': '1',
      'Sec-Fetch-Site': 'same-site',
      'Sec-Fetch-Mode': 'cors',
      'Sec-Fetch-Dest': 'empty',
      'X-Requested-With': 'mark.via',
      'Content-Type': 'application/json;charset=UTF-8',
      'User-Agent': PC_UA,
      'Origin': 'https://yun.139.com',
      'Referer': 'https://yun.139.com/',
      'Accept': 'application/json, text/plain, */*',
    };
    return CloudHttp.postJson(url, plainBody, headers);
  };

  /** 列目录请求体（字段顺序与 Kotlin 一致；pageCursor 必须是真正的 JSON null，否则服务端回吐第一页） */
  const listBody = (dirId: string, cursor: string | null): string => {
    const cursorJson: string = cursor === null ? 'null' : JSON.stringify(cursor);
    const body: string =
      `{"pageInfo":{"pageSize":${PAGE_SIZE},"pageCursor":${cursorJson}},` +
      `"orderBy":"updated_at","orderDirection":"DESC","parentFileId":${JSON.stringify(dirId)},` +
      `"imageThumbnailStyleList":["Small","Large"]}`;
    return body;
  };

  const client: CloudProviderClient = {
    kind: CloudKind.C139,
    title: CloudKind.title(CloudKind.C139),

    // 真实校验：请求根目录第一页；昵称取 Cookie 中的账号字段
    validate: async (credential: string): Promise<string> => {
      const authorization: string = requireAuthorization(credential);
      const json: Record<string, Object> =
        await cloudPost(FILE_LIST_URL, listBody(ROOT_ID, null), authorization);
      checkCloud(json, '登录态校验失败');
      const nick: string = extractAccount(credential);
      return nick.length > 0 ? nick : '天翼云盘用户';
    },

    rootId: (): string => ROOT_ID,

    // 对应 Kotlin fetchCloudPage/listCloudFiles：updated_at 降序 + pageCursor 翻页 + fid 去重
    listDir: async (credential: string, dirId: string): Promise<CloudFile[]> => {
      const authorization: string = requireAuthorization(credential);
      const all: CloudFile[] = [];
      const seen: Set<string> = new Set<string>();
      let cursor: string | null = null;
      for (let page = 0; page < MAX_PAGES; page++) {
        const json: Record<string, Object> =
          await cloudPost(FILE_LIST_URL, listBody(dirId, cursor), authorization);
        checkCloud(json, '获取文件列表失败');
        const data: Record<string, Object> | undefined = jObj(json['data']);
        if (!data) {
          break;
        }
        const items: Array<Object> = jArr(data['items']);
        for (const entry of items) {
          const it: Record<string, Object> | undefined = jObj(entry);
          if (!it) {
            continue;
          }
          const fid: string = jStr(it, 'fileId');
          // 按 fid 去重：updated_at 排序翻页时边界项可能重复返回
          if (fid.length === 0 || seen.has(fid)) {
            continue;
          }
          seen.add(fid);
          const file: CloudFile = {
            fid: fid,
            name: jStr(it, 'name'),
            size: jNum(it, 'size'),
            isDir: jStr(it, 'type') === 'folder',
            pickToken: fid,
            modifyTime: jStr(it, 'updatedAt'),
          };
          all.push(file);
        }
        // nextPageCursor 为真 JSON null / 缺失 → 末页；字符串 "null" 与游标未推进同样终止
        const rawCursor: Object | undefined = data['nextPageCursor'];
        if (rawCursor === undefined || rawCursor === null) {
          break;
        }
        const next: string = jStr(data, 'nextPageCursor');
        if (next.length === 0 || next === 'null' || next === cursor) {
          break;
        }
        cursor = next;
      }
      return all;
    },

    // 对应 Kotlin getDownloadUrl：POST getDownloadUrl → data.url（OBS 预签名直链，900s）
    getDownloadLink: async (credential: string, file: CloudFile): Promise<CloudDownloadLink> => {
      const authorization: string = requireAuthorization(credential);
      const body: string = `{"fileId":${JSON.stringify(file.fid)}}`;
      const json: Record<string, Object> = await cloudPost(DOWNLOAD_URL, body, authorization);
      checkCloud(json, '获取下载链接失败');
      const data: Record<string, Object> | undefined = jObj(json['data']);
      const url: string = data ? jStr(data, 'url') : '';
      if (url.length === 0) {
        throw new Error('下载链接为空（文件可能已被删除或链接已过期）');
      }
      // 响应不含 name（§4.6）时用列表文件名；直链仅要求 PC UA + 官方 Referer（Kotlin downloadHeaders）
      const name: string = data ? jStr(data, 'name') : '';
      const size: number = data ? jNum(data, 'size') : 0;
      const dlHeaders: Record<string, string> = {
        'User-Agent': PC_UA,
        'Referer': 'https://yun.139.com/',
      };
      const link: CloudDownloadLink = {
        url: url,
        fileName: name.length > 0 ? name : file.name,
        size: size > 0 ? size : file.size,
        headers: dlHeaders,
      };
      return link;
    },
  };
  return client;
}

/** 天翼云盘登录入口：Cookie 凭证（authorization 或 Os_SSo_Sid+RMKEY 任一形态合法） */
export const C139_SPEC: ProviderSpec = {
  kind: CloudKind.C139,
  title: CloudKind.title(CloudKind.C139),
  loginUrl: 'https://yun.139.com/m/#/login',
  cookieDomain: 'https://yun.139.com',
  credentialType: CredentialType.COOKIE,
  isPlausible: (c: string): boolean => isValidC139Cookie(c),
};
