import { util } from '@kit.ArkTS';
import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { CloudFile, CloudDownloadLink, CloudKind, CredentialType, ProviderSpec } from './CloudTypes';
import { CloudProviderClient } from './CloudProviders';
import { CloudHttp, CloudHttpResult, jObj, jArr, jStr, jNum } from './CloudHttp';
import { Logger } from '../common/Logger';

/**
 * 蓝奏云优享版 API（移植自 Kotlin ILanzouApi/ILanzouConstants 的
 * 「账密登录 + 个人盘浏览 + 取直链」子集）：
 *  - 凭证为「账号:密码」，登录换取 appToken（认证参数 uuid + appToken 走 URL query，
 *    appToken 特殊编码：标准 query 编码后把 %3A 还原为字面冒号）；
 *  - 请求头需补全 Chrome 客户端提示头，否则站方 CDN/WAF 会对“裸”客户端返回空列表；
 *  - 取直链端点以 302 Location 跳到文件本体，必须禁用自动重定向后读 Location；
 *    CloudHttp 未暴露 maxRedirects 选项，此端点单独走 http.createHttp（本文件唯一不走
 *    CloudHttp 的请求）；其余 JSON 端点全部走 CloudHttp。
 */

const TAG: string = 'ILanzouApi';

// ---------------- 常量（对应 Kotlin ILanzouConstants） ----------------

const API_BASE: string = 'https://apis.ilanzou.com';
const WEB_SITE: string = 'https://www.ilanzou.com';
const DOWNLOAD_REFERER: string = `${WEB_SITE}/`;

const WEB_UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) ' +
  'Chrome/131.0.0.0 Safari/537.36';

const DEV_TYPE: string = '6';
const DEV_MODEL: string = 'chrome';
const DEV_VERSION: string = '125';

/** 页大小固定 60（文档 §3.1） */
const PAGE_SIZE: number = 60;
/** 翻页封顶（Kotlin while(page <= 1000)，防异常死循环） */
const MAX_PAGES: number = 1000;

/** 根目录 id */
const ROOT_FOLDER_ID: string = '0';

/** AES 密钥（文档 §6.1，16 字节 → AES128） */
const AES_KEY: string = 'lanZouY-disk-app';

/** 文件夹 id 前缀 d: / 文件 id 前缀 f:（文档 §3.1 ID 规范） */
const FOLDER_PREFIX: string = 'd:';
const FILE_PREFIX: string = 'f:';

const TIMEOUT_MS: number = 20000;

// 端点
const GET_UUID_URL: string = `${API_BASE}/unproved/getUuid`;
const LOGIN_URL: string = `${API_BASE}/unproved/login`;
const ACCOUNT_MAP_URL: string = `${API_BASE}/proved/user/account/map`;
const FILE_LIST_URL: string = `${API_BASE}/proved/record/file/list`;
const FILE_REDIRECT_URL: string = `${API_BASE}/unproved/file/redirect`;

// 校验正则
const UUID_RE: RegExp = /^[A-Za-z0-9_-]{8,128}$/;
const APP_TOKEN_RE: RegExp = /^[A-Za-z0-9._~+/=:!%&?\-]+$/;

// 错误文案（对应 Kotlin strings_err_api2 的 e2_ilanzou_*）
const MSG_LOGIN_EXPIRED: string = '蓝奏优享登录已过期，请重新登录';
/** 409 + text/html 访问验证内部标记（不透出给用户） */
const MSG_ACCESS_CHALLENGE: string = '__ilanzou_access_challenge__';

// ---------------- 内部类型 ----------------

/** 「账号:密码」解析结果 */
interface ILanzouCredential {
  name: string;
  pwd: string;
}

/** 登录会话（进程内缓存，按原始凭证串隔离多账号，不入库） */
interface ILanzouSession {
  uuid: string;
  appToken: string;
  userId: string;
  nickname: string;
}

/** URL query 键值对（对应 Kotlin Pair<String, String>） */
interface ILanzouKV {
  k: string;
  v: string;
}

/** 禁用重定向的取链响应（只取本逻辑需要的字段） */
interface ILanzouRedirectResp {
  code: number;
  body: string;
  location: string;
}

/** 模块级会话缓存（key 为原始凭证串） */
const SESSIONS: Map<string, ILanzouSession> = new Map<string, ILanzouSession>();

// ---------------- 基础辅助 ----------------

/** AES/ECB/PKCS5 加密 → 小写十六进制（对应 Kotlin aesHex） */
function aesHex(plain: string): string {
  const encoder: util.TextEncoder = new util.TextEncoder();
  const keyGen: cryptoFramework.SymKeyGenerator = cryptoFramework.createSymKeyGenerator('AES128');
  const key: cryptoFramework.SymKey = keyGen.convertKeySync({ data: encoder.encodeInto(AES_KEY) });
  const cipher: cryptoFramework.Cipher = cryptoFramework.createCipher('AES128|ECB|PKCS5');
  cipher.initSync(cryptoFramework.CryptoMode.ENCRYPT_MODE, key, null);
  const out: cryptoFramework.DataBlob = cipher.doFinalSync({ data: encoder.encodeInto(plain) });
  let hex: string = '';
  for (let i: number = 0; i < out.data.length; i++) {
    const h: string = out.data[i].toString(16);
    hex += h.length === 1 ? `0${h}` : h;
  }
  return hex;
}

/** java.net.URLEncoder 等价编码：非保留字符全部 %XX（大写），空格转 + */
function javaUrlEncode(value: string): string {
  const bytes: Uint8Array = new util.TextEncoder().encodeInto(value);
  let out: string = '';
  for (let i: number = 0; i < bytes.length; i++) {
    const b: number = bytes[i];
    if ((b >= 0x41 && b <= 0x5a) || (b >= 0x61 && b <= 0x7a) || (b >= 0x30 && b <= 0x39) ||
      b === 0x2e || b === 0x2d || b === 0x2a || b === 0x5f) {
      out += String.fromCharCode(b);
    } else if (b === 0x20) {
      out += '+';
    } else {
      const h: string = b.toString(16).toUpperCase().padStart(2, '0');
      out += `%${h}`;
    }
  }
  return out;
}

/** appToken 特殊编码：标准 query 编码后把 %3A 还原为字面冒号（对应 Kotlin encodeToken） */
function encodeToken(value: string): string {
  return javaUrlEncode(value).replace(/%3A/g, ':');
}

/** 取第一个非空白串并去除首尾空白；全部空白返回 ''（对应 Kotlin firstNonBlank） */
function firstNonBlank(values: string[]): string {
  for (const v of values) {
    if (v.trim().length > 0) {
      return v.trim();
    }
  }
  return '';
}

/** 安全读响应头字段（头对象键统一小写；可能为字符串或数组） */
function headerString(headers: Object, name: string): string {
  try {
    const map: Record<string, Object> = headers as Record<string, Object>;
    const v: Object | undefined = map[name];
    if (typeof v === 'string') {
      return v;
    }
    if (Array.isArray(v)) {
      const arr: Object[] = v as Object[];
      if (arr.length > 0 && typeof arr[0] === 'string') {
        return arr[0] as string;
      }
    }
  } catch (e) {
    // 头解析失败按缺失处理
  }
  return '';
}

/** 公共请求头（对应 Kotlin commonHeaders；Chrome 提示头缺失会被 WAF 拒绝，见文件头注释） */
function commonHeaders(json: boolean): Record<string, string> {
  const headers: Record<string, string> = {
    'User-Agent': WEB_UA,
    'Origin': WEB_SITE,
    'Referer': DOWNLOAD_REFERER,
    'Accept': 'application/json, text/plain, */*',
    'Accept-Language': 'zh-CN,zh;q=0.9',
    'sec-ch-ua': '"Google Chrome";v="131", "Chromium";v="131", "Not_A Brand";v="24"',
    'sec-ch-ua-mobile': '?0',
    'sec-ch-ua-platform': '"Windows"',
    'sec-fetch-dest': 'empty',
    'sec-fetch-mode': 'cors',
    'sec-fetch-site': 'same-site',
  };
  if (json) {
    headers['Content-Type'] = 'application/json; charset=utf-8';
  }
  return headers;
}

/** URL 组装（对应 Kotlin buildUrl）：公共参数顺序固定，appToken 非空才带，extra=true 加 extra=2 */
function buildUrl(path: string, uuid: string, appToken: string, extra: boolean,
  params: ILanzouKV[], timestamp: string = aesHex(`${Date.now()}`)): string {
  const parts: ILanzouKV[] = [];
  parts.push({ k: 'uuid', v: uuid });
  parts.push({ k: 'devType', v: DEV_TYPE });
  parts.push({ k: 'devCode', v: uuid });
  parts.push({ k: 'devModel', v: DEV_MODEL });
  parts.push({ k: 'devVersion', v: DEV_VERSION });
  parts.push({ k: 'appVersion', v: '' });
  parts.push({ k: 'timestamp', v: timestamp });
  if (appToken.trim().length > 0) {
    parts.push({ k: 'appToken', v: appToken });
  }
  if (extra) {
    parts.push({ k: 'extra', v: '2' });
  }
  for (const p of params) {
    parts.push(p);
  }
  const segs: string[] = [];
  for (const p of parts) {
    segs.push(`${p.k}=${encodeToken(p.v)}`);
  }
  return `${path}?${segs.join('&')}`;
}

/** 解析「账号:密码」凭证（第一个冒号分割，密码可含冒号；对应 Kotlin login 前置校验） */
function parseCredential(credential: string): ILanzouCredential {
  const idx: number = credential.indexOf(':');
  if (idx < 0) {
    throw new Error('蓝奏优享凭证格式应为「账号:密码」');
  }
  const cred: ILanzouCredential = {
    name: credential.substring(0, idx).trim(),
    pwd: credential.substring(idx + 1),
  };
  if (cred.name.length === 0 || cred.pwd.length === 0) {
    throw new Error('请输入蓝奏优享账号和密码');
  }
  if (cred.name.length > 254) {
    throw new Error('蓝奏优享用户名过长');
  }
  if (cred.pwd.length > 256) {
    throw new Error('蓝奏优享密码过长');
  }
  return cred;
}

// ---------------- 响应处理（对应 Kotlin exec/execLogin/checkCode） ----------------

/** 业务码：缺失/非法按 -1（对应 Kotlin optInt("code", -1)） */
function codeOf(json: Record<string, Object>): number {
  const raw: Object | undefined = json['code'];
  if (typeof raw === 'number') {
    return raw;
  }
  if (typeof raw === 'string') {
    const n: number = Number(raw);
    if (Number.isFinite(n)) {
      return n;
    }
  }
  return -1;
}

/** 业务码校验：200 通过；-1/-2 登录失效；其余请求失败（对应 Kotlin checkCode） */
function checkCode(json: Record<string, Object>): void {
  const code: number = codeOf(json);
  if (code === 200) {
    return;
  }
  if (code === -1 || code === -2) {
    throw new Error(MSG_LOGIN_EXPIRED);
  }
  throw new Error(`蓝奏优享请求失败（${code}），请检查登录信息或稍后重试`);
}

function isLoginExpired(e: Object): boolean {
  return e instanceof Error && e.message === MSG_LOGIN_EXPIRED;
}

function isAccessChallenge(e: Object): boolean {
  return e instanceof Error && e.message === MSG_ACCESS_CHALLENGE;
}

/** 统一转 Error 后再抛（ArkTS 限制 throw 类型，catch 变量为任意类型） */
function asError(e: Object): Error {
  return e instanceof Error ? e : new Error(`${e}`);
}

/** 通用执行（对应 Kotlin doExec）：401/403 登录失效；409+html 访问验证；解析失败+html 同为访问验证 */
async function doExec(method: string, url: string, body: string): Promise<Record<string, Object>> {
  const hasBody: boolean = body.length > 0;
  const resp: CloudHttpResult = hasBody
    ? await CloudHttp.request(method, url, commonHeaders(true), body)
    : await CloudHttp.request(method, url, commonHeaders(false));
  const ct: string = headerString(resp.headers as Object, 'content-type').toLowerCase();
  if (resp.code < 200 || resp.code >= 300) {
    if (resp.code === 401 || resp.code === 403) {
      throw new Error(MSG_LOGIN_EXPIRED);
    }
    if (resp.code === 409 && ct.includes('text/html')) {
      throw new Error(MSG_ACCESS_CHALLENGE);
    }
    throw new Error(`蓝奏优享请求失败（${resp.code}），请检查登录信息或稍后重试`);
  }
  let json: Record<string, Object>;
  try {
    json = JSON.parse(resp.body) as Record<string, Object>;
  } catch (e) {
    if (ct.includes('text/html')) {
      throw new Error(MSG_ACCESS_CHALLENGE);
    }
    throw new Error(`蓝奏优享请求失败（${resp.code}），请检查登录信息或稍后重试`);
  }
  checkCode(json);
  return json;
}

/** 执行 + 409 访问验证自动重试一次（对应 Kotlin exec） */
async function exec(method: string, url: string, body: string): Promise<Record<string, Object>> {
  try {
    return await doExec(method, url, body);
  } catch (e) {
    if (!isAccessChallenge(e)) {
      throw asError(e);
    }
    // 访问验证：无 JS 计算 acw_sc__v2，二次仍失败即提示（文档「设置 Cookie 后最多重放一次」）
    try {
      return await doExec(method, url, body);
    } catch (retry) {
      if (isAccessChallenge(retry)) {
        throw new Error('蓝奏优享的访问验证未通过，请稍后重试或使用网页登录');
      }
      throw asError(retry);
    }
  }
}

/** 登录专用执行（对应 Kotlin doExecLogin）：code != 200 时原样透出服务端 msg（如「密码错误」） */
async function doExecLogin(url: string, body: string): Promise<Record<string, Object>> {
  const resp: CloudHttpResult = await CloudHttp.request('POST', url, commonHeaders(true), body);
  const ct: string = headerString(resp.headers as Object, 'content-type').toLowerCase();
  if (resp.code < 200 || resp.code >= 300) {
    if (resp.code === 409 && ct.includes('text/html')) {
      throw new Error(MSG_ACCESS_CHALLENGE);
    }
    throw new Error(`蓝奏优享请求失败（${resp.code}）`);
  }
  let json: Record<string, Object>;
  try {
    json = JSON.parse(resp.body) as Record<string, Object>;
  } catch (e) {
    if (ct.includes('text/html')) {
      throw new Error(MSG_ACCESS_CHALLENGE);
    }
    throw new Error(`蓝奏优享请求失败（${resp.code}）`);
  }
  if (codeOf(json) !== 200) {
    const msg: string = jStr(json, 'msg');
    throw new Error(msg.length > 0 ? msg : '蓝奏优享登录失败，请检查账号密码');
  }
  return json;
}

/** 登录请求 + 409 访问验证自动重试一次（对应 Kotlin execLogin） */
async function execLogin(url: string, body: string): Promise<Record<string, Object>> {
  try {
    return await doExecLogin(url, body);
  } catch (e) {
    if (!isAccessChallenge(e)) {
      throw asError(e);
    }
    try {
      return await doExecLogin(url, body);
    } catch (retry) {
      if (isAccessChallenge(retry)) {
        throw new Error('蓝奏优享的访问验证未通过，请稍后重试');
      }
      throw asError(retry);
    }
  }
}

// ---------------- 会话与文件列表 ----------------

/** 账号信息（对应 Kotlin fetchAccountInfo，best-effort）：userId 供取链签名用，nickname 供展示 */
async function fillAccountInfo(session: ILanzouSession): Promise<void> {
  const url: string = buildUrl(ACCOUNT_MAP_URL, session.uuid, session.appToken, true, []);
  const json: Record<string, Object> = await exec('GET', url, '');
  const map: Record<string, Object> | undefined = jObj(json['map']);
  if (map === undefined) {
    return;
  }
  const userId: string = jStr(map, 'userId').trim();
  if (userId.length > 0) {
    session.userId = userId;
  }
  const nick: string = firstNonBlank([jStr(map, 'nickName'), jStr(map, 'nickname'), jStr(map, 'account')]);
  if (nick.length > 0) {
    session.nickname = nick;
  }
}

/** 获取（或复用缓存）登录会话：getUuid → login → 账号信息（对应 Kotlin 登录链路） */
async function obtainSession(credential: string): Promise<ILanzouSession> {
  const cached: ILanzouSession | undefined = SESSIONS.get(credential);
  if (cached !== undefined) {
    return cached;
  }
  const cred: ILanzouCredential = parseCredential(credential);
  // 设备标识
  const uuidJson: Record<string, Object> = await exec('GET', buildUrl(GET_UUID_URL, '', '', true, []), '');
  const uuid: string = jStr(uuidJson, 'uuid');
  if (!UUID_RE.test(uuid)) {
    throw new Error('蓝奏优享未返回有效设备标识');
  }
  // 账号密码登录
  const loginJson: Record<string, Object> =
    await execLogin(buildUrl(LOGIN_URL, uuid, '', true, []),
      JSON.stringify({ 'loginName': cred.name, 'loginPwd': cred.pwd }));
  const data: Record<string, Object> | undefined = jObj(loginJson['data']);
  const token: string = data !== undefined ? jStr(data, 'appToken') : '';
  if (token.length < 16 || !APP_TOKEN_RE.test(token)) {
    throw new Error('蓝奏优享未返回登录凭据，请切换网页登录');
  }
  const session: ILanzouSession = {
    uuid: uuid,
    appToken: token,
    userId: '',
    nickname: '蓝奏优享用户',
  };
  // 账号信息 best-effort：失败不阻断登录（userId 缺失时取链前会再补一次）
  try {
    await fillAccountInfo(session);
  } catch (e) {
    Logger.warn(TAG, `蓝奏优享账号信息获取失败：${JSON.stringify(e)}`);
  }
  SESSIONS.set(credential, session);
  return session;
}

/** 列表项 → CloudFile（对应 Kotlin parseItem）：fileType==2 为目录；文件 size 单位 KiB → 字节 */
function parseItem(item: Record<string, Object>): CloudFile | undefined {
  const isDir: boolean = jNum(item, 'fileType') === 2;
  const id: string = (isDir ? jStr(item, 'folderId') : jStr(item, 'fileId')).trim();
  if (id.length === 0 || id === '0') {
    return undefined;
  }
  const file: CloudFile = {
    fid: (isDir ? FOLDER_PREFIX : FILE_PREFIX) + id,
    name: isDir ? jStr(item, 'folderName') : jStr(item, 'fileName'),
    size: isDir ? 0 : jNum(item, 'fileSize') * 1024,
    isDir: isDir,
    pickToken: '',
    modifyTime: firstNonBlank([jStr(item, 'updTime'), jStr(item, 'addTime')]),
  };
  return file;
}

/** 文件列表自动翻页（对应 Kotlin listFiles）：空页/末页终止，整页无新增视为分页异常 */
async function listFiles(session: ILanzouSession, folderId: string): Promise<CloudFile[]> {
  const all: CloudFile[] = [];
  const seen: Set<string> = new Set<string>();
  let page: number = 1;
  while (page <= MAX_PAGES) {
    const params: ILanzouKV[] = [
      { k: 'offset', v: `${page}` },
      { k: 'limit', v: `${PAGE_SIZE}` },
      { k: 'folderId', v: folderId },
      { k: 'type', v: '0' },
    ];
    const url: string = buildUrl(FILE_LIST_URL, session.uuid, session.appToken, true, params);
    const json: Record<string, Object> = await exec('GET', url, '');
    const list: Array<Object> = jArr(json['list']);
    if (list.length === 0) {
      break;
    }
    let added: number = 0;
    for (const entry of list) {
      const it: Record<string, Object> | undefined = jObj(entry);
      if (it === undefined) {
        continue;
      }
      const file: CloudFile | undefined = parseItem(it);
      if (file !== undefined && !seen.has(file.fid)) {
        seen.add(file.fid);
        all.push(file);
        added++;
      }
    }
    if (added === 0) {
      throw new Error('蓝奏优享分页重复或不完整，请重新打开目录');
    }
    const totalPage: number = jNum(json, 'totalPage');
    if (totalPage > 0 && page >= totalPage) {
      break;
    }
    if (totalPage <= 0 && list.length < PAGE_SIZE) {
      break;
    }
    page++;
  }
  return all;
}

// ---------------- 取直链（对应 Kotlin getDownloadLink） ----------------

/** Location 解析（对应 java.net.URI(API_BASE).resolve）：绝对/根相对/普通相对三类 */
function resolveLocation(location: string): string {
  if (location.startsWith('http://') || location.startsWith('https://')) {
    return location;
  }
  if (location.startsWith('//')) {
    return `https:${location}`;
  }
  if (location.startsWith('/')) {
    return API_BASE + location;
  }
  return `${API_BASE}/${location}`;
}

/** 下载直链所需请求头（对应 Kotlin downloadHeaders） */
function downloadHeaders(): Record<string, string> {
  const headers: Record<string, string> = {
    'User-Agent': WEB_UA,
    'Referer': DOWNLOAD_REFERER,
    'Origin': WEB_SITE,
  };
  return headers;
}

/** 禁用自动重定向的 GET（maxRedirects=0 读 302 Location；本文件唯一不走 CloudHttp 的请求） */
function requestNoRedirect(url: string): Promise<ILanzouRedirectResp> {
  return new Promise<ILanzouRedirectResp>((resolve: (r: ILanzouRedirectResp) => void,
    reject: (e: Object) => void): void => {
    const req: http.HttpRequest = http.createHttp();
    const options: http.HttpRequestOptions = {
      method: http.RequestMethod.GET,
      header: commonHeaders(false),
      expectDataType: http.HttpDataType.STRING,
      readTimeout: TIMEOUT_MS,
      connectTimeout: TIMEOUT_MS,
      usingCache: false,
      maxRedirects: 0,
    };
    req.request(url, options).then((resp: http.HttpResponse): void => {
      req.destroy();
      const rawBody: Object = resp.result ?? '';
      const text: string = typeof rawBody === 'string' ? rawBody as string : JSON.stringify(rawBody);
      const result: ILanzouRedirectResp = {
        code: resp.responseCode,
        body: text,
        location: headerString(resp.header, 'location'),
      };
      resolve(result);
    }).catch((e: BusinessError): void => {
      req.destroy();
      Logger.warn(TAG, `redirect 请求失败 code=${e.code} msg=${e.message}`);
      reject(new Error(`蓝奏优享未返回下载地址（重定向请求失败 code=${e.code}）`));
    });
  });
}

/**
 * 取下载直链（对应 Kotlin getDownloadLink）：
 * downloadId = AES('<fileId>|<userId>')、auth = AES('<fileId>|<ts>')，timestamp 与 auth 同一 ts；
 * 302 → Location；否则 JSON url / data.url。该接口不带 extra=2。
 */
async function fetchDownloadLink(session: ILanzouSession, file: CloudFile,
  fileId: string): Promise<CloudDownloadLink> {
  let userId: string = session.userId;
  if (userId.length === 0) {
    // 登录时账号信息获取失败的话，取链前再补一次（downloadId 签名需要 userId）
    try {
      await fillAccountInfo(session);
      userId = session.userId;
    } catch (e) {
      Logger.warn(TAG, `蓝奏优享账号信息获取失败：${JSON.stringify(e)}`);
    }
  }
  const ts: number = Date.now();
  const encTs: string = aesHex(`${ts}`);
  const params: ILanzouKV[] = [
    { k: 'enable', v: '1' },
    { k: 'downloadId', v: aesHex(`${fileId}|${userId}`) },
    { k: 'auth', v: aesHex(`${fileId}|${ts}`) },
    { k: 'timestamp', v: encTs },
  ];
  const url: string = buildUrl(FILE_REDIRECT_URL, session.uuid, session.appToken, false, params, encTs);
  const resp: ILanzouRedirectResp = await requestNoRedirect(url);
  const location: string = resp.location.trim();
  if (resp.code >= 300 && resp.code < 400 && location.length > 0) {
    const link: CloudDownloadLink = {
      url: resolveLocation(location),
      fileName: file.name,
      size: file.size,
      headers: downloadHeaders(),
    };
    return link;
  }
  let json: Record<string, Object>;
  try {
    json = JSON.parse(resp.body) as Record<string, Object>;
  } catch (e) {
    throw new Error('蓝奏优享未返回下载地址');
  }
  checkCode(json);
  const data: Record<string, Object> | undefined = jObj(json['data']);
  const linkUrl: string = firstNonBlank([jStr(json, 'url'), data !== undefined ? jStr(data, 'url') : '']);
  if (linkUrl.length === 0) {
    throw new Error('蓝奏优享未返回下载地址，请检查文件权限');
  }
  const link: CloudDownloadLink = {
    url: linkUrl,
    fileName: file.name,
    size: file.size,
    headers: downloadHeaders(),
  };
  return link;
}

// ---------------- Provider ----------------

export function makeILanzouProvider(): CloudProviderClient {
  /** 去掉 id 的 d: / f: 前缀（rootId 或目录条目透传时可能带前缀） */
  const stripPrefix = (id: string, prefix: string): string => {
    return id.startsWith(prefix) ? id.substring(prefix.length) : id;
  };

  const client: CloudProviderClient = {
    kind: CloudKind.ILANZOU,
    title: CloudKind.title(CloudKind.ILANZOU),

    // 真实校验：强制重新登录一轮（uuid → login → 账号信息），返回昵称
    validate: async (credential: string): Promise<string> => {
      SESSIONS.delete(credential);
      const session: ILanzouSession = await obtainSession(credential);
      return session.nickname;
    },

    rootId: (): string => ROOT_FOLDER_ID,

    // 对应 Kotlin listFiles：offset 翻页（页大小 60），登录失效自动重登一次并重试
    listDir: async (credential: string, dirId: string): Promise<CloudFile[]> => {
      const folderId: string = stripPrefix(dirId, FOLDER_PREFIX);
      const attempt = async (): Promise<CloudFile[]> => {
        const session: ILanzouSession = await obtainSession(credential);
        return await listFiles(session, folderId);
      };
      try {
        return await attempt();
      } catch (e) {
        if (!isLoginExpired(e)) {
          throw asError(e);
        }
        SESSIONS.delete(credential);
        return await attempt();
      }
    },

    // 对应 Kotlin getDownloadLink：302 Location 或 JSON url；登录失效自动重登一次并重试
    getDownloadLink: async (credential: string, file: CloudFile): Promise<CloudDownloadLink> => {
      const fileId: string = stripPrefix(file.fid, FILE_PREFIX);
      const attempt = async (): Promise<CloudDownloadLink> => {
        const session: ILanzouSession = await obtainSession(credential);
        return await fetchDownloadLink(session, file, fileId);
      };
      try {
        return await attempt();
      } catch (e) {
        if (!isLoginExpired(e)) {
          throw asError(e);
        }
        SESSIONS.delete(credential);
        return await attempt();
      }
    },
  };
  return client;
}

/** 蓝奏云优享登录入口：账密凭证（「账号:密码」，token 形态） */
export const ILANZOU_SPEC: ProviderSpec = {
  kind: CloudKind.ILANZOU,
  title: CloudKind.title(CloudKind.ILANZOU),
  loginUrl: 'https://www.ilanzou.com',
  cookieDomain: 'https://www.ilanzou.com',
  credentialType: CredentialType.TOKEN,
  isPlausible: (c: string): boolean => c.length > 0 && c.includes(':'),
};
