import { CloudFile, CloudDownloadLink, CloudKind, CredentialType, ProviderSpec } from './CloudTypes';
import { CloudProviderClient } from './CloudProviders';
import { CloudHttp, jObj, jArr, jStr, jBool } from './CloudHttp';

/**
 * 光鸭云盘 API（对应 Kotlin GuangYaApi/GuangYaConstants 的「个人盘浏览 + 取直链」子集）。
 * 凭证为账号 access token（Authorization: Bearer）；
 * 业务 API 带 did/dt/traceparent 头；账号 API 带一整套 X-Device-* 头（设备匿名生成）。
 */

const CLIENT_ID: string = 'aMe-8VSlkrbQXpUR';
const API_BASE: string = 'https://api.guangyapan.com';
const ACCOUNT_BASE: string = 'https://account.guangyapan.com';
const WEB_SITE: string = 'https://www.guangyapan.com';
/** 下载直链必须携带的 Referer（Kotlin DOWNLOAD_REFERER） */
const DOWNLOAD_REFERER: string = WEB_SITE + '/';
const WEB_UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

/** 个人盘列目录 */
const FILE_LIST: string = API_BASE + '/userres/v1/file/get_file_list';
/** 个人盘取下载地址 */
const RES_DOWNLOAD: string = API_BASE + '/userres/v1/get_res_download_url';
/** 账号信息 */
const USER_ME: string = ACCOUNT_BASE + '/v1/user/me';

/** 根目录 id（Kotlin ROOT_PARENT_ID，空串） */
const ROOT_PARENT_ID: string = '';
/** 分页大小 */
const PAGE_SIZE: number = 100;

// ---------------- 内部辅助（对应 Kotlin GuangYaConstants / GuangYaApi 私有方法） ----------------

/** 生成 n 位十六进制随机串 */
function randomHex(len: number): string {
  const chars: string = '0123456789abcdef';
  let out: string = '';
  for (let i = 0; i < len; i++) {
    out += chars.charAt(Math.floor(Math.random() * 16));
  }
  return out;
}

/** 生成 32 位十六进制设备 id */
function newDeviceId(): string {
  return randomHex(32);
}

/** 形如 wdi10.<32位十六进制><32位十六进制> 的设备签名 */
function newDeviceSign(deviceId: string): string {
  return `wdi10.${deviceId}${randomHex(32)}`;
}

/** X-Device-Id：取签名中第一个 "." 之后的 32 个字符；不足则回退 deviceId */
function deviceIdFromSign(deviceSign: string, fallback: string): string {
  const idx: number = deviceSign.indexOf('.');
  if (idx < 0) {
    return fallback;
  }
  const rest: string = deviceSign.substring(idx + 1);
  return rest.length >= 32 ? rest.substring(0, 32) : fallback;
}

/** 生成 traceparent（每次请求重新生成） */
function newTraceparent(): string {
  return `00-${randomHex(32)}-${randomHex(16)}-01`;
}

/** 取第一个非空白串 */
function firstNonBlank(values: string[]): string {
  for (const v of values) {
    const t: string = v.trim();
    if (t.length > 0) {
      return t;
    }
  }
  return '';
}

/** 字符串转数字；非法返回 0（Kotlin toLongOrNull ?: 0L） */
function strToLong(s: string): number {
  const n: number = Number(s);
  return Number.isFinite(n) ? n : 0;
}

/** 布尔字段容错取值（缺失用默认；兼容 true/'true'） */
function optBoolOrDefault(json: Record<string, Object>, key: string, dft: boolean): boolean {
  const raw: Object | undefined = json[key];
  if (raw === undefined || raw === null) {
    return dft;
  }
  if (typeof raw === 'boolean') {
    return raw as boolean;
  }
  if (typeof raw === 'string') {
    const s: string = (raw as string).toLowerCase();
    if (s === 'true') {
      return true;
    }
    if (s === 'false') {
      return false;
    }
  }
  return dft;
}

/** 业务成功判定（Kotlin isSuccess） */
function isSuccess(json: Record<string, Object>): boolean {
  if (!optBoolOrDefault(json, 'success', true)) {
    return false;
  }
  if (jStr(json, 'error').length > 0) {
    return false;
  }
  const code: string = jStr(json, 'code');
  return code.length === 0 || code === '0';
}

/** 业务响应 data 节点；少数接口字段直接在顶层，故回退顶层（Kotlin dataOf） */
function dataOf(json: Record<string, Object>): Record<string, Object> | undefined {
  const data: Record<string, Object> | undefined = jObj(json['data']);
  if (data !== undefined) {
    return data;
  }
  return Object.keys(json).length > 0 ? json : undefined;
}

/** 业务码错误映射（Kotlin checkBusiness） */
function checkBusiness(json: Record<string, Object>, fallback: string): void {
  if (isSuccess(json)) {
    return;
  }
  const code: string = jStr(json, 'code');
  const serverMsg: string = firstNonBlank([jStr(json, 'msg'), jStr(json, 'message'), jStr(json, 'error_description')]);
  let mapped: string = '';
  if (code === '209') {
    mapped = '光鸭分享提取码错误或缺失';
  } else if (code === '200' || code === '201' || code === '202') {
    mapped = '光鸭分享已取消、过期或不可访问';
  } else if (code === '205' || code === '206' || code === '207' || code === '504') {
    mapped = '光鸭分享下载受限，请在官网确认该分享的下载权限';
  } else if (code === '157') {
    mapped = '光鸭网盘空间不足';
  } else if (serverMsg.length > 0) {
    mapped = serverMsg;
  } else {
    mapped = `${fallback}（code=${code}）`;
  }
  throw new Error(mapped);
}

/** 列表阵列字段：不同接口用 list/items/files/records/content 等多种命名（逐个兼容） */
function listArrayOf(data: Record<string, Object>): Array<Object> {
  const keys: string[] = ['list', 'items', 'files', 'records', 'content'];
  for (const key of keys) {
    const arr: Array<Object> = jArr(data[key]);
    if (arr.length > 0) {
      return arr;
    }
  }
  return [];
}

/** 单条文件解析（Kotlin parseFile） */
function parseFile(item: Record<string, Object>): CloudFile {
  const fid: string = firstNonBlank([jStr(item, 'fileId'), jStr(item, 'file_id'), jStr(item, 'id'),
    jStr(item, 'resId'), jStr(item, 'resourceId')]);
  const name: string = firstNonBlank([jStr(item, 'fileName'), jStr(item, 'name'), jStr(item, 'filename'),
    jStr(item, 'dirName'), jStr(item, 'title')]);
  const size: number = strToLong(firstNonBlank([jStr(item, 'fileSize'), jStr(item, 'size'), jStr(item, 'file_size')]));
  const resType: string = jStr(item, 'resType');
  const dirType: string = jStr(item, 'dirType');
  let isDir: boolean;
  if (resType === '2') {
    isDir = true;
  } else if (resType === '1') {
    isDir = false;
  } else {
    // 兜底判定：布尔字段 / dirName / type 字样 / 无扩展名且 dirType=1
    const typeLower: string = jStr(item, 'type').toLowerCase();
    const fileTypeLower: string = jStr(item, 'fileType').toLowerCase();
    isDir = jBool(item, 'isDir') || jBool(item, 'isdir') || jBool(item, 'dir')
      || jBool(item, 'isFolder') || jBool(item, 'folder')
      || jStr(item, 'dirName').length > 0
      || typeLower === 'folder' || typeLower === 'dir' || typeLower === 'directory' || typeLower === '0'
      || fileTypeLower === 'folder' || fileTypeLower === 'dir' || fileTypeLower === 'directory' || fileTypeLower === '0'
      || (!name.includes('.') && dirType === '1');
  }
  const time: string = firstNonBlank([jStr(item, 'updatedAt'), jStr(item, 'updateAt'), jStr(item, 'updated_at'),
    jStr(item, 'updateTime'), jStr(item, 'mtime'), jStr(item, 'utime'),
    jStr(item, 'createdAt'), jStr(item, 'createTime'), jStr(item, 'ctime')]);
  const file: CloudFile = {
    fid: fid,
    name: name,
    size: size,
    isDir: isDir,
    pickToken: '',
    modifyTime: time,
  };
  return file;
}

// ---------------- Provider ----------------

export function makeGuangYaProvider(): CloudProviderClient {
  // 未登录侧业务请求兜底设备 id（Kotlin publicDeviceId，业务 API 始终需要 did）
  const anonDid: string = newDeviceId();

  /** 业务 API 请求头（Kotlin businessRequest）：did/dt/traceparent + Bearer */
  const bizHeaders = (token: string): Record<string, string> => {
    const headers: Record<string, string> = {
      'Accept': 'application/json, text/plain, */*',
      'Content-Type': 'application/json',
      'User-Agent': WEB_UA,
      'Origin': WEB_SITE,
      'Referer': DOWNLOAD_REFERER,
      'dt': '4',
      'traceparent': newTraceparent(),
      'did': anonDid,
      'Authorization': `Bearer ${token}`,
    };
    return headers;
  };

  /** 账号 API 请求头（Kotlin accountRequest）：X-Device-* 全套 + Bearer */
  const accountHeaders = (deviceId: string, deviceSign: string, token: string): Record<string, string> => {
    const headers: Record<string, string> = {
      'X-Client-Id': CLIENT_ID,
      'X-Client-Version': '0.0.1',
      'X-Device-Id': encodeURIComponent(deviceId),
      'X-Device-Model': 'chrome%2F131.0.0.0',
      'X-Device-Name': 'PC-Chrome',
      'X-Device-Sign': encodeURIComponent(deviceSign),
      'X-Os-Version': 'Win32',
      'X-Platform-Version': '1',
      'X-Protocol-Version': '301',
      'X-Sdk-Version': '9.1.3',
      'Accept': 'application/json, text/plain, */*',
      'Origin': WEB_SITE,
      'Referer': WEB_SITE + '/',
      'Accept-Language': 'zh-CN',
      'User-Agent': WEB_UA,
      'Authorization': `Bearer ${token}`,
    };
    return headers;
  };

  const client: CloudProviderClient = {
    kind: CloudKind.GUANGYA,
    title: CloudKind.title(CloudKind.GUANGYA),

    // 对应 Kotlin fetchAccountInfo：GET /v1/user/me，设备匿名生成
    validate: async (credential: string): Promise<string> => {
      const deviceSign: string = newDeviceSign(newDeviceId());
      const did: string = deviceIdFromSign(deviceSign, newDeviceId());
      const json: Record<string, Object> =
        await CloudHttp.getJson(USER_ME, accountHeaders(did, deviceSign, credential));
      if (!isSuccess(json)) {
        throw new Error('登录态校验失败，Token 可能已过期');
      }
      const userId: string = firstNonBlank([jStr(json, 'sub'), jStr(json, 'user_id'), jStr(json, 'userId')]);
      if (userId.length === 0) {
        throw new Error('响应缺少用户信息，Token 可能已过期');
      }
      const nick: string = firstNonBlank([jStr(json, 'nickname'), jStr(json, 'nick_name'),
        jStr(json, 'name'), jStr(json, 'username')]);
      return nick.length > 0 ? nick : '光鸭云盘用户';
    },

    rootId: (): string => ROOT_PARENT_ID,

    // 对应 Kotlin listCloudFiles：POST file/get_file_list，page 从 0 自动翻页 + fid 去重
    listDir: async (credential: string, dirId: string): Promise<CloudFile[]> => {
      const all: CloudFile[] = [];
      const seen: Set<string> = new Set<string>();
      let page = 0;
      while (page < 1000) {
        const bodyObj: Record<string, Object> = {
          'parentId': dirId,
          'pageSize': PAGE_SIZE,
          'orderBy': 0,
          'sortType': 0,
          'page': page,
        };
        const json: Record<string, Object> =
          await CloudHttp.postJson(FILE_LIST, JSON.stringify(bodyObj), bizHeaders(credential));
        checkBusiness(json, '获取文件列表失败');
        const data: Record<string, Object> | undefined = dataOf(json);
        if (!data) {
          break;
        }
        const arr: Array<Object> = listArrayOf(data);
        const files: CloudFile[] = [];
        for (const entry of arr) {
          const it: Record<string, Object> | undefined = jObj(entry);
          if (!it) {
            continue;
          }
          files.push(parseFile(it));
        }
        if (files.length === 0) {
          break;
        }
        let added = 0;
        for (const f of files) {
          if (!seen.has(f.fid)) {
            seen.add(f.fid);
            all.push(f);
            added++;
          }
        }
        if (added === 0) {
          throw new Error('光鸭文件列表分页重复，请重试');
        }
        const total: number = strToLong(jStr(data, 'total'));
        if (total > 0 && all.length >= total) {
          break;
        }
        if (total <= 0 && files.length < PAGE_SIZE) {
          break;
        }
        page++;
      }
      return all;
    },

    // 对应 Kotlin getDownloadLink：POST get_res_download_url
    getDownloadLink: async (credential: string, file: CloudFile): Promise<CloudDownloadLink> => {
      const bodyObj: Record<string, Object> = { 'fileId': file.fid };
      const json: Record<string, Object> =
        await CloudHttp.postJson(RES_DOWNLOAD, JSON.stringify(bodyObj), bizHeaders(credential));
      checkBusiness(json, '获取下载地址失败');
      const data: Record<string, Object> | undefined = dataOf(json);
      if (!data) {
        throw new Error('光鸭未返回有效下载地址，请确认下载权限');
      }
      const url: string = firstNonBlank([jStr(data, 'signedURL'), jStr(data, 'signedUrl'), jStr(data, 'downloadUrl'),
        jStr(data, 'download_url'), jStr(data, 'url'), jStr(data, 'cdnUrl')]);
      if (url.length === 0) {
        throw new Error('光鸭未返回有效下载地址，请确认下载权限');
      }
      const sizeRaw: string = jStr(data, 'size');
      const sizeNum: number = Number(sizeRaw);
      const size: number = sizeRaw.length > 0 && Number.isFinite(sizeNum) ? sizeNum : file.size;
      // 直链为签名 CDN 地址：仅带 UA + Referer，不携带 Authorization/Cookie（与网页端下载一致）
      const dlHeaders: Record<string, string> = {
        'User-Agent': WEB_UA,
        'Referer': DOWNLOAD_REFERER,
      };
      const link: CloudDownloadLink = {
        url: url,
        fileName: file.name,
        size: size,
        headers: dlHeaders,
      };
      return link;
    },
  };
  return client;
}

/** 光鸭登录入口：Bearer Token 凭证（网页登录后取 access token） */
export const GUANGYA_SPEC: ProviderSpec = {
  kind: CloudKind.GUANGYA,
  title: CloudKind.title(CloudKind.GUANGYA),
  loginUrl: WEB_SITE + '/',
  cookieDomain: WEB_SITE,
  credentialType: CredentialType.TOKEN,
  isPlausible: (c: string): boolean => c.length > 0,
};
