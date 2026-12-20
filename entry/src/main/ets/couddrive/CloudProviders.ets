import { util } from '@kit.ArkTS';
import { CloudFile, CloudDownloadLink, CloudKind, CredentialType, ProviderSpec } from './CloudTypes';
import { CloudHttp, CloudHttpResult, jObj, jArr, jStr, jNum, jBool } from './CloudHttp';
import { Pan115Crypto } from './Pan115Crypto';
import { makeXunleiProvider, XUNLEI_SPEC } from './XunleiApi';
import { makeC139Provider, C139_SPEC } from './C139Api';
import { makeGuangYaProvider, GUANGYA_SPEC } from './GuangYaApi';
import { makeILanzouProvider, ILANZOU_SPEC } from './ILanzouApi';
import { makeLanzouProvider, LANZOU_SPEC } from './LanzouApi';
import { Logger } from '../common/Logger';

/**
 * 各网盘的 API 实现（对应 Kotlin 的 QuarkApi/UCApi/BaiduApi/Pan115Api/Pan123Api 的
 * 「个人盘浏览 + 取直链」子集）：
 *  - 夸克/UC：共用一套 clouddrive API，仅域名、pr、UA 不同；
 *  - 百度：网页通道 api/list + filemetas 取 dlink；
 *  - 115：webapi files 列表 + proapi 电脑端加密接口取直链（大文件唯一通道）；
 *  - 123云盘：Bearer Token + auth-key/auth-value 签名头 + download_info 取直链。
 */

const TAG: string = 'CloudProviders';

/** 115 网页/客户端 UA（115 按 UA 判定「客户端」发放大文件直链） */
const UA_115: string = 'Mozilla/5.0 115Browser/26.0.6.2';
/** 夸克系 API 强制 UA（kkdo 抓包） */
const UA_QUARK: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
  'quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.12-a038f7b798 Safari/537.36 Channel/pckk_other_ch';
const UA_BAIDU_WEB: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';
const UA_123_WEB: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/127.0.0.0 Safari/537.36';

/** 云盘客户端统一接口（全部为函数类型属性，否则对象字面量无法实现） */
export interface CloudProviderClient {
  kind: string;
  title: string;
  /** 校验凭证有效性，返回昵称；失败抛错 */
  validate: (credential: string) => Promise<string>;
  rootId: () => string;
  /** 列目录（自动翻页，返回该目录全部条目，目录在前由 UI 排） */
  listDir: (credential: string, dirId: string) => Promise<CloudFile[]>;
  /** 取下载直链（含下载所需请求头） */
  getDownloadLink: (credential: string, file: CloudFile) => Promise<CloudDownloadLink>;
}

// ---------------- 夸克 / UC（同一套 API） ----------------

interface QuarkConfig {
  kind: string;
  apiBase: string;
  pr: string;
  origin: string;
}

function makeQuarkProvider(cfg: QuarkConfig): CloudProviderClient {
  const listHeaders = (cookie: string): Record<string, string> => {
    const headers: Record<string, string> = {
      'Cookie': cookie,
      'User-Agent': UA_QUARK,
      'Origin': cfg.origin,
      'Referer': `${cfg.origin}/`,
      'Accept': 'application/json, text/plain, */*',
    };
    return headers;
  };

  const client: CloudProviderClient = {
    kind: cfg.kind,
    title: CloudKind.title(cfg.kind),

    validate: async (credential: string): Promise<string> => {
      const headers: Record<string, string> = {
        'Cookie': credential,
        'User-Agent': UA_QUARK,
        'Referer': `${cfg.origin}/`,
      };
      const json: Record<string, Object> =
        await CloudHttp.getJson(`${cfg.origin}/account/info`, headers);
      const ok: boolean = (typeof json['success'] === 'boolean' && (json['success'] as boolean) === true)
        || jStr(json, 'code') === 'OK';
      if (!ok) {
        throw new Error('登录态校验失败，请在网页中完成登录后再保存');
      }
      const data: Record<string, Object> | undefined = jObj(json['data']);
      const nick: string = jStr(data, 'nickname') || jStr(data, 'fullname');
      return nick.length > 0 ? nick : `${CloudKind.title(cfg.kind)}用户`;
    },

    rootId: (): string => '0',

    listDir: async (credential: string, dirId: string): Promise<CloudFile[]> => {
      const all: CloudFile[] = [];
      let page = 1;
      const size = 100;
      let cookie: string = credential;
      while (page <= 100) {
        const url: string =
          `${cfg.apiBase}/1/clouddrive/file/sort?pr=${cfg.pr}&fr=pc&uc_param_str=` +
          `&pdir_fid=${encodeURIComponent(dirId)}&_page=${page}&_size=${size}` +
          `&_fetch_total=1&_fetch_sub_dirs=0&_sort=file_type:asc,updated_at:desc&fetch_all_file=1`;
        const resp: CloudHttpResult = await CloudHttp.request('GET', url, listHeaders(cookie));
        const merged: string | null = CloudHttp.mergeSetCookie(cookie, resp.headers);
        if (merged !== null) {
          cookie = merged;
        }
        const json: Object = JSON.parse(resp.body) as Object;
        const data: Record<string, Object> | undefined = jObj((json as Record<string, Object>)['data']);
        const list: Array<Object> = jArr(data ? data['list'] : undefined);
        for (const item of list) {
          const it: Record<string, Object> | undefined = jObj(item);
          if (!it) {
            continue;
          }
          const file: CloudFile = {
            fid: jStr(it, 'fid'),
            name: jStr(it, 'file_name') || jStr(it, 'fname'),
            size: jNum(it, 'size'),
            isDir: jBool(it, 'dir'),
            pickToken: '',
            modifyTime: jStr(it, 'updated_at'),
          };
          if (file.fid.length > 0) {
            all.push(file);
          }
        }
        if (list.length < size) {
          break;
        }
        page++;
      }
      return all;
    },

    getDownloadLink: async (credential: string, file: CloudFile): Promise<CloudDownloadLink> => {
      const headers: Record<string, string> = listHeaders(credential);
      headers['Content-Type'] = 'application/json;charset=UTF-8';
      const url: string = `${cfg.apiBase}/1/clouddrive/file/download?pr=${cfg.pr}&fr=pc`;
      const json: Record<string, Object> =
        await CloudHttp.postJson(url, JSON.stringify({ fids: [file.fid] }), headers);
      const statusOk: boolean = (typeof json['status'] === 'number' && (json['status'] as number) === 200)
        || jNum(json, 'code') === 0;
      if (!statusOk) {
        throw new Error(`取直链失败：${jStr(json, 'message') || '未知错误'}`);
      }
      const arr: Array<Object> = jArr(json['data']);
      if (arr.length === 0) {
        throw new Error('响应缺少下载链接');
      }
      const item: Record<string, Object> | undefined = jObj(arr[0]);
      const link: string = jStr(item, 'download_url');
      if (link.length === 0) {
        throw new Error('下载链接为空（可能需要会员或文件已被删除）');
      }
      const dlHeaders: Record<string, string> = {
        'Cookie': credential,
        'User-Agent': UA_QUARK,
        'Referer': `${cfg.origin}/`,
        'Origin': cfg.origin,
      };
      return {
        url: link,
        fileName: jStr(item, 'file_name') || jStr(item, 'filename') || file.name,
        size: jNum(item, 'size') || file.size,
        headers: dlHeaders,
      };
    },
  };
  return client;
}

// ---------------- 百度网盘 ----------------

function makeBaiduProvider(): CloudProviderClient {
  const BAIDU_APP_ID = '250528';
  const baseHeaders = (cookie: string): Record<string, string> => {
    const headers: Record<string, string> = {
      'Cookie': cookie,
      'User-Agent': UA_BAIDU_WEB,
      'Referer': 'https://pan.baidu.com/disk/main',
    };
    return headers;
  };

  const templateVariable = async (cookie: string, fields: string): Promise<Record<string, Object> | undefined> => {
    const url: string = `https://pan.baidu.com/api/gettemplatevariable` +
      `?clienttype=0&app_id=${BAIDU_APP_ID}&web=1&fields=${encodeURIComponent(fields)}`;
    const json: Record<string, Object> = await CloudHttp.getJson(url, baseHeaders(cookie));
    if (jNum(json, 'errno') !== 0) {
      return undefined;
    }
    return jObj(json['result']);
  };

  const client: CloudProviderClient = {
    kind: CloudKind.BAIDU,
    title: CloudKind.title(CloudKind.BAIDU),

    validate: async (credential: string): Promise<string> => {
      if (!credential.includes('BDUSS=')) {
        throw new Error('Cookie 缺少 BDUSS 字段');
      }
      const result: Record<string, Object> | undefined = await templateVariable(credential, '["username"]');
      if (!result) {
        throw new Error('登录态校验失败（errno 非零），Cookie 可能已过期');
      }
      const nick: string = jStr(result, 'username');
      return nick.length > 0 ? nick : '百度网盘用户';
    },

    rootId: (): string => '/',

    listDir: async (credential: string, dirId: string): Promise<CloudFile[]> => {
      const all: CloudFile[] = [];
      let page = 1;
      const num = 100;
      while (page <= 50) {
        const url: string = `https://pan.baidu.com/api/list?channel=chunlei&clienttype=0` +
          `&app_id=${BAIDU_APP_ID}&web=1&page=${page}&num=${num}&order=time&desc=1` +
          `&dir=${encodeURIComponent(dirId)}`;
        const json: Record<string, Object> = await CloudHttp.getJson(url, baseHeaders(credential));
        if (jNum(json, 'errno') !== 0) {
          throw new Error(`获取文件列表失败（errno=${jNum(json, 'errno')}），Cookie 可能已过期`);
        }
        const list: Array<Object> = jArr(json['list']);
        for (const item of list) {
          const it: Record<string, Object> | undefined = jObj(item);
          if (!it) {
            continue;
          }
          const file: CloudFile = {
            fid: jStr(it, 'fs_id'),
            name: jStr(it, 'server_filename'),
            size: jNum(it, 'size'),
            isDir: jNum(it, 'isdir') === 1,
            pickToken: jStr(it, 'path'),
            modifyTime: jStr(it, 'server_mtime'),
          };
          if (file.fid.length > 0) {
            all.push(file);
          }
        }
        if (list.length < num) {
          break;
        }
        page++;
      }
      return all;
    },

    getDownloadLink: async (credential: string, file: CloudFile): Promise<CloudDownloadLink> => {
      const tkResult: Record<string, Object> | undefined = await templateVariable(credential, '["bdstoken"]');
      const bdstoken: string = tkResult ? jStr(tkResult, 'bdstoken') : '';
      if (bdstoken.length === 0) {
        throw new Error('获取 bdstoken 失败，Cookie 可能已过期');
      }
      const fsids: string = encodeURIComponent(`["${file.fid}"]`);
      const url: string = `https://pan.baidu.com/api/filemetas?dlink=1&fsids=${fsids}` +
        `&bdstoken=${bdstoken}&clienttype=0&app_id=${BAIDU_APP_ID}&web=1`;
      const json: Record<string, Object> = await CloudHttp.getJson(url, baseHeaders(credential));
      if (jNum(json, 'errno') !== 0) {
        throw new Error(`获取下载链接失败（errno=${jNum(json, 'errno')}）`);
      }
      const info: Array<Object> = jArr(json['info']);
      if (info.length === 0) {
        throw new Error('响应缺少文件信息');
      }
      const dlink: string = jStr(jObj(info[0]), 'dlink');
      if (dlink.length === 0) {
        throw new Error('下载链接为空');
      }
      const dlHeaders: Record<string, string> = {
        'Cookie': credential,
        'User-Agent': UA_BAIDU_WEB,
        'Referer': 'https://pan.baidu.com/disk/main',
      };
      return {
        url: dlink,
        fileName: file.name,
        size: file.size,
        headers: dlHeaders,
      };
    },
  };
  return client;
}

// ---------------- 115 网盘 ----------------

function makePan115Provider(): CloudProviderClient {
  const baseHeaders = (cookie: string): Record<string, string> => {
    const headers: Record<string, string> = {
      'Cookie': cookie,
      'User-Agent': UA_115,
      'Referer': 'https://115.com/',
    };
    return headers;
  };

  /** 下载响应里可能下发 CDN Cookie，一并带回给下载引擎 */
  const buildDownloadHeaders = (cookie: string, respHeaders: Record<string, string>): Record<string, string> => {
    let finalCookie: string = cookie;
    const rawSetCookie: string = respHeaders['set-cookie'] ?? respHeaders['Set-Cookie'] ?? '';
    if (rawSetCookie.length > 0) {
      // set-cookie 可能是多段（分号分隔），逐段取 name=value 追加
      const segments: string[] = rawSetCookie.split(/,(?=[^;]+?=)/);
      for (const seg of segments) {
        const pair: string = seg.split(';')[0].trim();
        if (pair.includes('=')) {
          finalCookie = `${finalCookie}; ${pair}`;
        }
      }
    }
    const headers: Record<string, string> = {
      'Cookie': finalCookie,
      'User-Agent': UA_115,
      'Referer': 'https://115.com/',
    };
    return headers;
  };

  const client: CloudProviderClient = {
    kind: CloudKind.PAN115,
    title: CloudKind.title(CloudKind.PAN115),

    validate: async (credential: string): Promise<string> => {
      if (!(credential.includes('UID=') && credential.includes('CID='))) {
        throw new Error('Cookie 缺少 UID/CID 字段');
      }
      const json: Record<string, Object> =
        await CloudHttp.getJson('https://webapi.115.com/user/info?ct=json', baseHeaders(credential));
      if (!(typeof json['state'] === 'boolean' && (json['state'] as boolean) === true)) {
        throw new Error('登录态校验失败，Cookie 可能已过期');
      }
      const data: Record<string, Object> | undefined = jObj(json['data']);
      const nick: string = jStr(data, 'user_name') || jStr(data, 'username');
      return nick.length > 0 ? nick : '115用户';
    },

    rootId: (): string => '0',

    listDir: async (credential: string, dirId: string): Promise<CloudFile[]> => {
      const all: CloudFile[] = [];
      let offset = 0;
      const limit = 100;
      while (offset < 10000) {
        const url: string = `https://webapi.115.com/files?aid=1&cid=${encodeURIComponent(dirId)}` +
          `&o=user_ptime&asc=0&offset=${offset}&show_dir=1&limit=${limit}` +
          `&snap=0&natsort=1&record_open_time=1&count_folders=1&format=json`;
        const json: Record<string, Object> = await CloudHttp.getJson(url, baseHeaders(credential));
        if (!(typeof json['state'] === 'boolean' && (json['state'] as boolean) === true)) {
          throw new Error(`获取文件列表失败：${jStr(json, 'error') || jStr(json, 'msg') || '未知错误'}`);
        }
        const list: Array<Object> = jArr(json['data']);
        for (const item of list) {
          const it: Record<string, Object> | undefined = jObj(item);
          if (!it) {
            continue;
          }
          // 115 目录项没有 fid（取 cid），文件项才有 fid；fc==0 为目录
          const fid: string = jStr(it, 'fid');
          const isDir: boolean = fid.length === 0 || jNum(it, 'fc') === 0;
          const id: string = isDir ? jStr(it, 'cid') : fid;
          if (id.length === 0) {
            continue;
          }
          const file: CloudFile = {
            fid: id,
            name: jStr(it, 'n'),
            size: isDir ? 0 : jNum(it, 's'),
            isDir: isDir,
            pickToken: jStr(it, 'pc'),
            modifyTime: jStr(it, 't'),
          };
          all.push(file);
        }
        if (list.length < limit) {
          break;
        }
        offset += limit;
      }
      return all;
    },

    getDownloadLink: async (credential: string, file: CloudFile): Promise<CloudDownloadLink> => {
      const pickCode: string = file.pickToken;
      if (pickCode.length === 0) {
        throw new Error('缺少 pickcode，无法取直链');
      }
      // 主通道：电脑端加密接口（网页端对大文件直接拒发 50028）
      try {
        const key: Uint8Array = Pan115Crypto.newKey();
        const payload: string = JSON.stringify({ pickcode: pickCode });
        const t: number = Math.floor(Date.now() / 1000);
        const url: string = `https://proapi.115.com/app/chrome/downurl?t=${t}`;
        const headers: Record<string, string> = {
          'Cookie': credential,
          'User-Agent': UA_115,
          'Referer': 'https://115.com/',
          'Content-Type': 'application/x-www-form-urlencoded',
        };
        const resp: CloudHttpResult =
          await CloudHttp.request('POST', url, headers, `data=${encodeURIComponent(Pan115Crypto.encode(payload, key))}`);
        const json: Record<string, Object> = JSON.parse(resp.body) as Record<string, Object>;
        if (!(typeof json['state'] === 'boolean' && (json['state'] as boolean) === true)) {
          throw new Error(jStr(json, 'error') || '电脑端接口被拒');
        }
        const encrypted: string = jStr(json, 'data');
        if (encrypted.length === 0) {
          throw new Error('响应缺少加密数据');
        }
        const decoded: Object = JSON.parse(Pan115Crypto.decode(encrypted, key)) as Object;
        const map: Record<string, Object> = decoded as Record<string, Object>;
        for (const k of Object.keys(map)) {
          const info: Record<string, Object> | undefined = jObj(map[k]);
          const urlObj: Record<string, Object> | undefined = info ? jObj(info['url']) : undefined;
          const link: string = urlObj ? jStr(urlObj, 'url') : '';
          if (link.length > 0) {
            return {
              url: link,
              fileName: info ? (jStr(info, 'file_name') || file.name) : file.name,
              size: info ? (jNum(info, 'file_size') > 0 ? jNum(info, 'file_size') : file.size) : file.size,
              headers: buildDownloadHeaders(credential, resp.headers),
            };
          }
        }
        throw new Error('响应中无可用直链');
      } catch (e) {
        Logger.warn(TAG, `115 电脑端取链失败，回退网页端：${JSON.stringify(e)}`);
      }
      // 兜底：网页端接口（小文件可用，响应头会下发 CDN Cookie）
      const url: string = `https://webapi.115.com/files/download?pickcode=${encodeURIComponent(pickCode)}`;
      const resp: CloudHttpResult = await CloudHttp.request('GET', url, baseHeaders(credential));
      const json: Record<string, Object> = JSON.parse(resp.body) as Record<string, Object>;
      if (!(typeof json['state'] === 'boolean' && (json['state'] as boolean) === true)) {
        throw new Error(`获取下载链接失败：${jStr(json, 'error') || '未知错误'}`);
      }
      const data: Record<string, Object> | undefined = jObj(json['data']);
      const link: string = data ? jStr(data, 'file_url') : '';
      if (link.length === 0) {
        throw new Error('下载链接为空（大文件请检查电脑端接口）');
      }
      return {
        url: link,
        fileName: data ? (jStr(data, 'file_name') || file.name) : file.name,
        size: data ? (jNum(data, 'file_size') > 0 ? jNum(data, 'file_size') : file.size) : file.size,
        headers: buildDownloadHeaders(credential, resp.headers),
      };
    },
  };
  return client;
}

// ---------------- 123 云盘 ----------------

/** 标准 CRC-32（IEEE 802.3）→ 8 位小写十六进制 */
function crc32Hex(input: string): string {
  const encoder: util.TextEncoder = new util.TextEncoder();
  const tmp: Uint8Array = new Uint8Array(input.length * 4);
  const written: number = encoder.encodeInto(input, tmp).written;
  const bytes: Uint8Array = tmp.subarray(0, written);
  let crc = 0xFFFFFFFF;
  for (let i = 0; i < bytes.length; i++) {
    crc ^= bytes[i];
    for (let b = 0; b < 8; b++) {
      crc = (crc >>> 1) ^ (0xEDB88320 & -(crc & 1));
    }
  }
  return ((crc ^ 0xFFFFFFFF) >>> 0).toString(16);
}

/** 123 签名结果 */
interface SignPair {
  key: string;
  value: string;
}

const SIGN_TABLE: string = 'adefghlmyijnopkqrstubcvwsz';
const SIGN_OFFSET: number = 57600;

/** 123 云盘签名（auth-key / auth-value），对应 Kotlin makeSign */
function makeSign(path: string): SignPair {
  const ts: number = Math.floor(Date.now() / 1000);
  const d: Date = new Date((ts + SIGN_OFFSET) * 1000);
  const minute: string =
    `${d.getUTCFullYear()}`.padStart(4, '0') +
    `${d.getUTCMonth() + 1}`.padStart(2, '0') +
    `${d.getUTCDate()}`.padStart(2, '0') +
    `${d.getUTCHours()}`.padStart(2, '0') +
    `${d.getUTCMinutes()}`.padStart(2, '0');
  let substituted: string = '';
  for (const ch of minute) {
    const idx: number = Number(ch);
    substituted += idx >= 0 && idx < SIGN_TABLE.length ? SIGN_TABLE[idx] : ch;
  }
  const authKey: string = crc32Hex(substituted);
  const random: number = Math.floor(Math.random() * 10000000);
  const data: string = `${ts}|${random}|${path}|web|3|${authKey}`;
  const authValue: string = `${ts}-${random}-${crc32Hex(data)}`;
  const pair: SignPair = { key: authKey, value: authValue };
  return pair;
}

function makePan123Provider(): CloudProviderClient {
  const authHeaders = (token: string, path: string): Record<string, string> => {
    const sign: SignPair = makeSign(path);
    const headers: Record<string, string> = {
      'platform': 'web',
      'app-version': '3',
      'authorization': `Bearer ${token}`,
      'loginuuid': 'yunx-harmony-client',
      'auth-key': sign.key,
      'auth-value': sign.value,
      'User-Agent': UA_123_WEB,
      'Accept': 'application/json, text/plain, */*',
    };
    return headers;
  };

  /** 123 直链解码：整段 base64 或 download-v2?params=<base64 URL-safe> */
  const decodeDownloadUrl = (downloadUrl: string): string => {
    const trimmed: string = downloadUrl.trim();
    const decoder: util.TextDecoder = util.TextDecoder.create('utf-8');
    try {
      if (!trimmed.includes('://')) {
        const b64: util.Base64Helper = new util.Base64Helper();
        const decoded: string = decoder.decodeWithStream(b64.decodeSync(trimmed));
        return decoded.startsWith('http') ? decoded : downloadUrl;
      }
      const idx: number = trimmed.indexOf('params=');
      if (idx < 0) {
        return downloadUrl;
      }
      let params: string = trimmed.substring(idx + 7);
      const andIdx: number = params.indexOf('&');
      if (andIdx >= 0) {
        params = params.substring(0, andIdx);
      }
      params = params.replace(/-/g, '+').replace(/_/g, '/');
      const b64: util.Base64Helper = new util.Base64Helper();
      return decoder.decodeWithStream(b64.decodeSync(params));
    } catch (e) {
      return downloadUrl;
    }
  };

  /** CDN auto_redirect=0 时返回 JSON redirect_url，循环跟随（最多 5 跳，仅读小响应） */
  const followRedirect = async (initialUrl: string): Promise<string> => {
    let url: string = initialUrl;
    for (let i = 0; i < 5; i++) {
      try {
        const headers: Record<string, string> = { 'User-Agent': UA_123_WEB };
        const resp: CloudHttpResult = await CloudHttp.request('GET', url, headers);
        if (resp.code >= 400 || resp.body.length > 8192 || !resp.body.startsWith('{')) {
          return url;
        }
        const json: Record<string, Object> = JSON.parse(resp.body) as Record<string, Object>;
        const data: Record<string, Object> | undefined = jObj(json['data']);
        const next: string = data ? jStr(data, 'redirect_url') : '';
        if (next.length === 0) {
          return url;
        }
        url = next;
      } catch (e) {
        return url;
      }
    }
    return url;
  };

  const client: CloudProviderClient = {
    kind: CloudKind.PAN123,
    title: CloudKind.title(CloudKind.PAN123),

    validate: async (credential: string): Promise<string> => {
      if (credential.length === 0) {
        throw new Error('未读取到登录凭证（authorToken）');
      }
      const json: Record<string, Object> =
        await CloudHttp.getJson('https://yun.123pan.cn/b/api/user/info', authHeaders(credential, '/b/api/user/info'));
      if (jNum(json, 'code') !== 0) {
        throw new Error(`登录态校验失败：${jStr(json, 'message') || 'code 非零'}`);
      }
      const data: Record<string, Object> | undefined = jObj(json['data']);
      const nick: string = jStr(data, 'Nickname');
      return nick.length > 0 ? nick : '123云盘用户';
    },

    rootId: (): string => '0',

    listDir: async (credential: string, dirId: string): Promise<CloudFile[]> => {
      const all: CloudFile[] = [];
      let next: string = '0';
      let guard = 0;
      while (guard < 200) {
        guard++;
        const url: string = `https://yun.123pan.cn/b/api/file/list/new?driveId=0&limit=100&next=${next}` +
          `&orderBy=update_time&orderDirection=desc&parentFileId=${encodeURIComponent(dirId)}` +
          `&trashed=false&SearchData=&Page=1&OnlyLookAbnormalFile=0` +
          `&event=homeListFile&operateType=1&inDirectSpace=false`;
        const json: Record<string, Object> =
          await CloudHttp.getJson(url, authHeaders(credential, '/b/api/file/list/new'));
        if (jNum(json, 'code') !== 0) {
          throw new Error(`获取文件列表失败：${jStr(json, 'message') || 'code 非零'}`);
        }
        const data: Record<string, Object> | undefined = jObj(json['data']);
        const list: Array<Object> = jArr(data ? data['InfoList'] : undefined);
        for (const item of list) {
          const it: Record<string, Object> | undefined = jObj(item);
          if (!it) {
            continue;
          }
          const file: CloudFile = {
            fid: jStr(it, 'FileId'),
            name: jStr(it, 'Filename'),
            size: jNum(it, 'Size'),
            isDir: jNum(it, 'Type') === 1,
            pickToken: jStr(it, 'Etag') && jStr(it, 'S3KeyFlag')
              ? `${jStr(it, 'Etag')}|${jStr(it, 'S3KeyFlag')}|${jStr(it, 'FileId')}`
              : jStr(it, 'FidToken'),
            modifyTime: jStr(it, 'UpdateAt'),
          };
          if (file.fid.length > 0) {
            all.push(file);
          }
        }
        const nextCursor: string = data ? jStr(data, 'Next') : '';
        if (nextCursor === '-1' || nextCursor.length === 0) {
          break;
        }
        next = nextCursor;
      }
      return all;
    },

    getDownloadLink: async (credential: string, file: CloudFile): Promise<CloudDownloadLink> => {
      // pickToken 形如 etag|s3keyFlag|fileId
      const parts: string[] = file.pickToken.split('|');
      const etag: string = parts.length > 0 ? parts[0] : '';
      const s3keyFlag: string = parts.length > 1 ? parts[1] : '';
      const bodyObj: Record<string, Object> = {
        'driveId': 0,
        'etag': etag,
        'fileId': Number(file.fid) || 0,
        's3keyFlag': s3keyFlag,
        'type': 0,
        'fileName': file.name,
        'size': file.size,
      };
      const headers: Record<string, string> =
        authHeaders(credential, '/api/file/download_info');
      headers['Content-Type'] = 'application/json;charset=UTF-8';
      const json: Record<string, Object> = await CloudHttp.postJson(
        'https://yun.123pan.cn/api/file/download_info', JSON.stringify(bodyObj), headers);
      if (jNum(json, 'code') !== 0) {
        throw new Error(`获取下载链接失败：${jStr(json, 'message') || 'code 非零'}`);
      }
      const data: Record<string, Object> | undefined = jObj(json['data']);
      const raw: string = data ? jStr(data, 'DownloadUrl') : '';
      if (raw.length === 0) {
        throw new Error('下载链接为空');
      }
      const decoded: string = decodeDownloadUrl(raw);
      const url: string = await followRedirect(decoded);
      const dlHeaders: Record<string, string> = { 'User-Agent': UA_123_WEB };
      return {
        url: url,
        fileName: file.name,
        size: file.size,
        headers: dlHeaders,
      };
    },
  };
  return client;
}

// ---------------- 注册表与登录入口描述 ----------------

const QUARK_CFG: QuarkConfig = { kind: CloudKind.QUARK, apiBase: 'https://drive-pc.quark.cn', pr: 'ucpro', origin: 'https://pan.quark.cn' };
const UC_CFG: QuarkConfig = { kind: CloudKind.UC, apiBase: 'https://pc-api.uc.cn', pr: 'UCBrowser', origin: 'https://drive.uc.cn' };

/** 各网盘的登录入口（WebView 登录页使用） */
export function providerSpecs(): ProviderSpec[] {
  const specs: ProviderSpec[] = [
    {
      kind: CloudKind.QUARK,
      title: CloudKind.title(CloudKind.QUARK),
      loginUrl: 'https://pan.quark.cn/?fr=pc&platform=pc',
      cookieDomain: 'https://pan.quark.cn',
      credentialType: CredentialType.COOKIE,
      isPlausible: (c: string): boolean => c.includes('__pus=') && c.includes('__puus='),
    },
    {
      kind: CloudKind.UC,
      title: CloudKind.title(CloudKind.UC),
      loginUrl: 'https://drive.uc.cn/',
      cookieDomain: 'https://drive.uc.cn',
      credentialType: CredentialType.COOKIE,
      isPlausible: (c: string): boolean => c.includes('__pus=') && c.includes('__puus='),
    },
    {
      kind: CloudKind.BAIDU,
      title: CloudKind.title(CloudKind.BAIDU),
      loginUrl: 'https://pan.baidu.com/',
      cookieDomain: 'https://pan.baidu.com',
      credentialType: CredentialType.COOKIE,
      isPlausible: (c: string): boolean => c.includes('BDUSS='),
    },
    {
      kind: CloudKind.PAN115,
      title: CloudKind.title(CloudKind.PAN115),
      loginUrl: 'https://115.com/',
      cookieDomain: 'https://115.com',
      credentialType: CredentialType.COOKIE,
      isPlausible: (c: string): boolean => c.includes('UID=') && c.includes('CID=') && c.includes('SEID='),
    },
    XUNLEI_SPEC,
    C139_SPEC,
    GUANGYA_SPEC,
    LANZOU_SPEC,
    ILANZOU_SPEC,
  ];
  return specs;
}

export const PAN123_SPEC: ProviderSpec = {
  kind: CloudKind.PAN123,
  title: CloudKind.title(CloudKind.PAN123),
  loginUrl: 'https://yun.123pan.cn/',
  cookieDomain: 'https://yun.123pan.cn',
  credentialType: CredentialType.TOKEN,
  isPlausible: (c: string): boolean => c.length > 0,
};

/** 按类型取客户端实现 */
export function providerOf(kind: string): CloudProviderClient {
  switch (kind) {
    case CloudKind.QUARK:
      return makeQuarkProvider(QUARK_CFG);
    case CloudKind.UC:
      return makeQuarkProvider(UC_CFG);
    case CloudKind.BAIDU:
      return makeBaiduProvider();
    case CloudKind.PAN115:
      return makePan115Provider();
    case CloudKind.PAN123:
      return makePan123Provider();
    case CloudKind.XUNLEI:
      return makeXunleiProvider();
    case CloudKind.C139:
      return makeC139Provider();
    case CloudKind.GUANGYA:
      return makeGuangYaProvider();
    case CloudKind.LANZOU:
      return makeLanzouProvider();
    case CloudKind.ILANZOU:
      return makeILanzouProvider();
    default:
      throw new Error(`不支持的网盘类型：${kind}`);
  }
}
