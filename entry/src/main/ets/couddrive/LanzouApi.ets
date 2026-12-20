import { util } from '@kit.ArkTS';
import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { CloudFile, CloudDownloadLink, CloudKind, CredentialType, ProviderSpec } from './CloudTypes';
import { CloudProviderClient } from './CloudProviders';
import { jObj, jArr, jStr } from './CloudHttp';
import { Logger } from '../common/Logger';

/**
 * 蓝奏云 API（移植自 Kotlin LanzouApi/LanzouConstants 的
 * 「账密登录 + 个人盘浏览 + 取直链」子集）：
 *  - 凭证支持「账号:密码」（官网 accounts.woozooo.com 登录，含 acw_sc__v2 人机校验）
 *    或直接粘贴 Cookie（须含 ylogin + phpdisk_info，对应 Kotlin saveCookie 路径）；
 *  - 个人盘：Cookie → mydisk.php 取 uid/vei → doupload.php 系列 task（47 文件夹 / 5 文件 / 22 分享）；
 *  - 取直链：task=22 生成分享链接 → 匿名分享解析链（iframe → ajaxm/ajaxfile → 探测验证）；
 *  - 登录/取链需要逐跳捕获 Set-Cookie 与禁重定向读 Location，CloudHttp 无法表达，
 *    本文件全部请求走自建 rawOnce（maxRedirects=0，与 ILanzouApi 的 requestNoRedirect 同理）。
 */

const TAG: string = 'LanzouApi';

// ---------------- 常量（对应 Kotlin LanzouConstants） ----------------

const WEB_UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

const MYDISK_URL: string = 'https://pc.woozooo.com/mydisk.php';
const MYDISK_FILES_URL: string = 'https://pc.woozooo.com/mydisk.php?item=files&action=index';
const DOUPLOAD_URL: string = 'https://pc.woozooo.com/doupload.php';
const ORIGIN: string = 'https://pc.woozooo.com';

const ACCOUNTS_URL: string = 'https://accounts.woozooo.com/accounts.php';
const ACCOUNTS_ORIGIN: string = 'https://accounts.woozooo.com';
const LOGIN_REF: string = 'pc.woozooo.com';

const ROOT_FOLDER_ID: string = '-1';

const MAX_FILE_PAGES: number = 1000;

const DOWN_IP_COOKIE: string = 'down_ip=1';

const FOLDER_PREFIX: string = 'd:';
const FILE_PREFIX: string = 'f:';

const TIMEOUT_MS: number = 20000;
/** 分享页响应体上限（Kotlin 2MB） */
const MAX_SHARE_PAGE: number = 2000000;
/** 表单响应体上限（Kotlin 4MB） */
const MAX_FORM_BODY: number = 4000000;

/** 域名族：lanzou*、lan[zs]o[ux]、lanzn，后缀 com/net/org/cn（issue #197 新增 lanzn 族） */
const LANZOU_HOST_RE: RegExp =
  /^(?:[a-z0-9-]+\.)*(?:lanzou[a-z]?|lan[zs]o[ux]|lanzn)\.(?:com|net|org|cn)$/i;

const MSG_LOGIN_EXPIRED: string = '蓝奏云登录已过期，请重新登录';

// ---------------- 内部类型 ----------------

/** 表单键值对（对应 Kotlin Pair<String, String>） */
interface LanzouKV {
  k: string;
  v: string;
}

/** 个人盘登录态参数（文档 §B1） */
interface LanzouLoginParams {
  uid: string;
  vei: string;
}

/** 分享链接信息（对应 Kotlin ShareInfo 子集） */
interface LanzouShareInfo {
  shareUrl: string;
  passcode: string;
}

/** 分享页解析结果（对应 Kotlin LanzouSharePage 子集：个人盘取直链只走单文件分享） */
interface LanzouSharePage {
  shareUrl: string;
  baseUrl: string;
  title: string;
  needsPwd: boolean;
  fileId: string;
  html: string;
  singleFile: CloudFile | undefined;
}

/** 会话（进程内缓存，key 为原始凭证串） */
interface LanzouSession {
  cookie: string;
  uid: string;
  vei: string;
  nickname: string;
}

/** 简化 URI（scheme://host/path） */
interface SimpleUri {
  scheme: string;
  host: string;
  path: string;
}

/** 单跳原始响应（禁自动重定向） */
interface LanzouRawResp {
  code: number;
  body: string;
  location: string;
  contentType: string;
  contentRange: string;
  contentLength: number;
  setCookies: string[];
}

/** HEAD 探测结果 */
interface LanzouHead {
  code: number;
  location: string;
  size: number;
  contentType: string;
}

/** 直链探测结果 */
interface LanzouProbe {
  url: string;
  size: number;
}

/** 模块级会话缓存（key 为原始凭证串） */
const SESSIONS: Map<string, LanzouSession> = new Map<string, LanzouSession>();

/** 按域 Cookie 罐（acw_sc__v2 / down_ip 等挑战与探测 Cookie） */
const COOKIE_JAR: Map<string, Map<string, string>> = new Map<string, Map<string, string>>();

// ---------------- 基础辅助 ----------------

function asError(e: Object): Error {
  return e instanceof Error ? e : new Error(`${e}`);
}

function isLoginExpired(e: Object): boolean {
  return e instanceof Error && e.message === MSG_LOGIN_EXPIRED;
}

function delay(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void): void => {
    setTimeout((): void => {
      resolve();
    }, ms);
  });
}

/** java.net.URLEncoder 等价编码（表单体） */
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

/** 表单编码（application/x-www-form-urlencoded） */
function formEncode(fields: LanzouKV[]): string {
  const parts: string[] = [];
  for (const f of fields) {
    parts.push(`${javaUrlEncode(f.k)}=${javaUrlEncode(f.v)}`);
  }
  return parts.join('&');
}

function firstNonBlank(values: string[]): string {
  for (const v of values) {
    if (v.trim().length > 0) {
      return v.trim();
    }
  }
  return '';
}

/** 简化 URI 解析（scheme://host/path?query），失败返回 undefined */
function parseUri(u: string): SimpleUri | undefined {
  const m: RegExpMatchArray | null = u.match(/^(https?):\/\/([^/?#]+)([^?#]*)/);
  if (m === null) {
    return undefined;
  }
  const uri: SimpleUri = { scheme: m[1], host: m[2], path: m[3] };
  return uri;
}

function hostOf(url: string): string {
  const uri: SimpleUri | undefined = parseUri(url);
  return uri !== undefined ? uri.host : '';
}

/** 相对地址合并：补全 //host、/path、?query、./、../（对应 Kotlin absolutize） */
function absolutize(base: string, target: string): string {
  if (target.startsWith('http://') || target.startsWith('https://')) {
    return target;
  }
  const uri: SimpleUri | undefined = parseUri(base);
  if (uri === undefined) {
    return target;
  }
  const root: string = `${uri.scheme}://${uri.host}`;
  if (target.startsWith('//')) {
    return `${uri.scheme}:${target}`;
  }
  if (target.startsWith('/')) {
    return root + target;
  }
  if (target.startsWith('?')) {
    return root + uri.path + target;
  }
  // 普通相对路径（./ ../）：回退拼 root（蓝奏页面只出现前三类，此处保守处理）
  const cleaned: string = target.replace(/^\.?\//, '');
  return `${root}/${cleaned}`;
}

/** 响应头取值（同名多值全部收集；头对象键大小写不敏感） */
function headerAll(headers: Object, name: string): string[] {
  const out: string[] = [];
  const lower: string = name.toLowerCase();
  try {
    const map: Record<string, Object> = headers as Record<string, Object>;
    for (const key of Object.keys(map)) {
      if (key.toLowerCase() !== lower) {
        continue;
      }
      const v: Object = map[key];
      if (typeof v === 'string') {
        out.push(v);
      } else if (Array.isArray(v)) {
        const arr: Object[] = v as Object[];
        for (const it of arr) {
          if (typeof it === 'string') {
            out.push(it as string);
          }
        }
      }
    }
  } catch (e) {
    // 头解析失败按缺失处理
  }
  return out;
}

function headerFirst(headers: Object, name: string): string {
  const all: string[] = headerAll(headers, name);
  return all.length > 0 ? all[0] : '';
}

function parseLongValue(s: string): number {
  if (s.length === 0) {
    return 0;
  }
  const n: number = Number(s);
  return Number.isFinite(n) ? Math.floor(n) : 0;
}

/** 业务码：缺失按 default（对应 Kotlin optInt(key, def)） */
function numOf(json: Record<string, Object>, key: string, def: number): number {
  const raw: Object | undefined = json[key];
  if (typeof raw === 'number') {
    return raw;
  }
  if (typeof raw === 'string') {
    const n: number = Number(raw);
    if (Number.isFinite(n)) {
      return n;
    }
  }
  return def;
}

/** 展示尺寸（"12.3 M"）→ 字节（对应 Kotlin parseDisplaySize） */
function parseDisplaySize(text: string): number {
  const t: string = text.trim();
  if (t.length === 0) {
    return 0;
  }
  const m: RegExpMatchArray | null = t.match(/([\d.]+)\s*([KMGT]?)/i);
  if (m === null) {
    return 0;
  }
  const value: number = Number(m[1]);
  if (!Number.isFinite(value)) {
    return 0;
  }
  const unit: string = m[2].toUpperCase();
  let factor: number = 1;
  if (unit === 'K') {
    factor = 1024;
  } else if (unit === 'M') {
    factor = 1024 * 1024;
  } else if (unit === 'G') {
    factor = 1024 * 1024 * 1024;
  } else if (unit === 'T') {
    factor = 1024 * 1024 * 1024 * 1024;
  }
  return Math.floor(value * factor);
}

/** 分享链接规范化：https、去 fragment、去尾部斜杠（对应 Kotlin normalizeShareUrl） */
function normalizeShareUrl(url: string): string {
  let u: string = url.trim();
  u = u.replace(/^http:\/\//i, 'https://');
  const hashIdx: number = u.indexOf('#');
  if (hashIdx >= 0) {
    u = u.substring(0, hashIdx);
  }
  while (u.endsWith('/')) {
    u = u.substring(0, u.length - 1);
  }
  return u;
}

// ---------------- Cookie 罐 ----------------

/** 把响应 Set-Cookie 写入 Cookie 罐（登录 jar 与模块级 jar 共用） */
function saveSetCookies(jar: Map<string, Map<string, string>>, host: string, setCookies: string[]): void {
  if (host.length === 0) {
    return;
  }
  for (const raw of setCookies) {
    const pair: string = raw.split(';')[0].trim();
    const eq: number = pair.indexOf('=');
    if (eq <= 0) {
      continue;
    }
    const name: string = pair.substring(0, eq).trim();
    const value: string = pair.substring(eq + 1).trim();
    if (name.length === 0 || value.length === 0) {
      continue;
    }
    let bucket: Map<string, string> | undefined = jar.get(host);
    if (bucket === undefined) {
      bucket = new Map<string, string>();
      jar.set(host, bucket);
    }
    bucket.set(name, value);
  }
}

/** 从 Cookie 罐拼 Cookie 请求头 */
function jarCookie(jar: Map<string, Map<string, string>>, host: string): string {
  const bucket: Map<string, string> | undefined = jar.get(host);
  if (bucket === undefined) {
    return '';
  }
  const parts: string[] = [];
  for (const k of bucket.keys()) {
    parts.push(`${k}=${bucket.get(k) ?? ''}`);
  }
  return parts.join('; ');
}

function setCookieJar(host: string, name: string, value: string): void {
  if (host.length === 0) {
    return;
  }
  let bucket: Map<string, string> | undefined = COOKIE_JAR.get(host);
  if (bucket === undefined) {
    bucket = new Map<string, string>();
    COOKIE_JAR.set(host, bucket);
  }
  bucket.set(name, value);
}

function cookieHeaderOf(host: string): string {
  return jarCookie(COOKIE_JAR, host);
}

/** 合并按域 Cookie 罐与调用方追加的 Cookie 串（如 down_ip=1） */
function mergedCookie(host: string, extra: string): string {
  const base: string = cookieHeaderOf(host);
  const e: string = extra.trim();
  if (base.length > 0 && e.length > 0) {
    return `${base}; ${e}`;
  }
  if (base.length > 0) {
    return base;
  }
  return e;
}

// ---------------- 原始 HTTP（禁自动重定向） ----------------

/**
 * 单跳 HTTP 请求（maxRedirects=0）：登录链需要逐跳捕获 Set-Cookie、
 * 探测链需要读 302 Location，故不走 CloudHttp（其内部自动跟随重定向）。
 */
function rawOnce(method: string, url: string, headers: Record<string, string>, body: string): Promise<LanzouRawResp> {
  return new Promise<LanzouRawResp>((resolve: (r: LanzouRawResp) => void,
    reject: (e: Object) => void): void => {
    const req: http.HttpRequest = http.createHttp();
    const m: http.RequestMethod = method === 'POST' ? http.RequestMethod.POST :
      method === 'HEAD' ? http.RequestMethod.HEAD : http.RequestMethod.GET;
    const options: http.HttpRequestOptions = {
      method: m,
      header: headers,
      expectDataType: http.HttpDataType.STRING,
      readTimeout: TIMEOUT_MS,
      connectTimeout: TIMEOUT_MS,
      usingCache: false,
      maxRedirects: 0,
    };
    if (body.length > 0 && m === http.RequestMethod.POST) {
      options.extraData = body;
    }
    req.request(url, options).then((resp: http.HttpResponse): void => {
      req.destroy();
      const rawBody: Object = resp.result ?? '';
      const text: string = typeof rawBody === 'string' ? rawBody as string : JSON.stringify(rawBody);
      const result: LanzouRawResp = {
        code: resp.responseCode,
        body: text,
        location: headerFirst(resp.header, 'location'),
        contentType: headerFirst(resp.header, 'content-type'),
        contentRange: headerFirst(resp.header, 'content-range'),
        contentLength: parseLongValue(headerFirst(resp.header, 'content-length')),
        setCookies: headerAll(resp.header, 'set-cookie'),
      };
      resolve(result);
    }).catch((e: BusinessError): void => {
      req.destroy();
      Logger.warn(TAG, `请求失败 ${method} code=${e.code} msg=${e.message}`);
      reject(new Error(`蓝奏云网络请求失败 code=${e.code}`));
    });
  });
}

/** 跟随重定向的 GET（≤8 跳，同头重发；对应 Kotlin client 默认跟随行为） */
async function rawFollowGet(url: string, headers: Record<string, string>): Promise<LanzouRawResp> {
  let current: string = url;
  let resp: LanzouRawResp | undefined = undefined;
  for (let hop: number = 0; hop < 8; hop++) {
    resp = await rawOnce('GET', current, headers, '');
    if (resp.code >= 300 && resp.code < 400 && resp.location.length > 0) {
      current = absolutize(current, resp.location);
      continue;
    }
    return resp;
  }
  if (resp === undefined) {
    throw new Error('蓝奏云网络请求失败');
  }
  return resp;
}

// ---------------- JS 人机校验（acw_sc__v2） ----------------

/** 计算 acw_sc__v2：40 位十六进制 arg1 按固定位置重排后与掩码逐字节异或（仅字符串运算，不执行页面脚本） */
function acwScV2(arg1: string): string {
  const pos: number[] = [
    15, 35, 29, 24, 33, 16, 1, 38, 10, 9, 19, 31, 40, 27, 22, 23, 25, 13, 6, 11,
    39, 18, 20, 8, 14, 21, 32, 26, 2, 30, 7, 4, 17, 5, 3, 28, 34, 37, 12, 36,
  ];
  const mask: string = '3000176000856006061501533003690027800375';
  const q: string[] = new Array<string>(pos.length).fill('');
  for (let x: number = 0; x < arg1.length; x++) {
    for (let z: number = 0; z < pos.length; z++) {
      if (pos[z] === x + 1) {
        q[z] = arg1[x];
      }
    }
  }
  const u: string = q.join('');
  let out: string = '';
  let i: number = 0;
  while (i + 2 <= u.length && i + 2 <= mask.length) {
    const a: number = parseInt(u.substring(i, i + 2), 16);
    const b: number = parseInt(mask.substring(i, i + 2), 16);
    out += (a ^ b).toString(16).padStart(2, '0');
    i += 2;
  }
  return out;
}

/** 页面若是 acw_sc__v2 校验页则返回应设置的 Cookie 值，否则 null */
function lanzouChallengeCookie(source: string): string | null {
  const m: RegExpMatchArray | null = source.match(/\barg1\s*=\s*'([0-9A-Fa-f]{40})'/);
  if (m === null) {
    return null;
  }
  return acwScV2(m[1]);
}

// ---------------- 登录（官网 accounts.woozooo.com） ----------------

/** 解析「账号:密码」凭证（第一个冒号分割，密码可含冒号） */
function parseCredential(credential: string): LanzouKV {
  const idx: number = credential.indexOf(':');
  if (idx < 0) {
    throw new Error('蓝奏云凭证格式应为「账号:密码」，或直接粘贴含 ylogin 与 phpdisk_info 的 Cookie');
  }
  const cred: LanzouKV = {
    k: credential.substring(0, idx).trim(),
    v: credential.substring(idx + 1),
  };
  if (cred.k.length === 0 || cred.v.length === 0) {
    throw new Error('请输入蓝奏云账号和密码');
  }
  return cred;
}

/**
 * 账号密码登录（对应 Kotlin login）：
 * POST accounts.php {task=uselogin, username, password, ref} → {zt, msgs}；
 * 人机校验页（arg1 + acw_sc__v2）本地计算 Cookie 后重试（≤4 次）；
 * 成功后 GET msgs 下发登录 Cookie，再访问文件页固定 PHPSESSID；
 * 返回 `ylogin=..; ...; phpdisk_info=..` Cookie 串。
 */
async function login(account: string, password: string): Promise<string> {
  const name: string = account.trim();
  if (name.length === 0 || password.length === 0) {
    throw new Error('请输入蓝奏云账号和密码');
  }
  const jar: Map<string, Map<string, string>> = new Map<string, Map<string, string>>();

  const postLogin = async (): Promise<string> => {
    const headers: Record<string, string> = {
      'User-Agent': WEB_UA,
      'Origin': ACCOUNTS_ORIGIN,
      'Referer': `${ACCOUNTS_ORIGIN}/accounts.php?action=login&ref=${LOGIN_REF}`,
      'X-Requested-With': 'XMLHttpRequest',
      'Accept': 'application/json, text/javascript, */*; q=0.01',
      'Content-Type': 'application/x-www-form-urlencoded',
    };
    const c: string = jarCookie(jar, 'accounts.woozooo.com');
    if (c.length > 0) {
      headers['Cookie'] = c;
    }
    const resp: LanzouRawResp = await rawOnce('POST', ACCOUNTS_URL, headers, formEncode([
      { k: 'task', v: 'uselogin' },
      { k: 'username', v: name },
      { k: 'password', v: password },
      { k: 'ref', v: LOGIN_REF },
    ]));
    saveSetCookies(jar, 'accounts.woozooo.com', resp.setCookies);
    return resp.body;
  };

  const jarGet = async (url: string, referer: string): Promise<void> => {
    let current: string = url;
    for (let hop: number = 0; hop < 8; hop++) {
      const host: string = hostOf(current);
      const headers: Record<string, string> = { 'User-Agent': WEB_UA, 'Referer': referer };
      const c: string = jarCookie(jar, host);
      if (c.length > 0) {
        headers['Cookie'] = c;
      }
      const resp: LanzouRawResp = await rawOnce('GET', current, headers, '');
      saveSetCookies(jar, host, resp.setCookies);
      if (resp.code >= 300 && resp.code < 400 && resp.location.length > 0) {
        current = absolutize(current, resp.location);
        continue;
      }
      return;
    }
  };

  let body: string = await postLogin();
  let attempt: number = 0;
  while (attempt < 4 && body.includes('arg1=') && !body.includes('"zt"')) {
    const m: RegExpMatchArray | null = body.match(/arg1\s*=\s*'([0-9A-Fa-f]{40})'/);
    if (m === null) {
      break;
    }
    saveSetCookies(jar, 'accounts.woozooo.com', [`acw_sc__v2=${acwScV2(m[1])}`]);
    body = await postLogin();
    attempt++;
  }

  let json: Record<string, Object>;
  try {
    json = JSON.parse(body) as Record<string, Object>;
  } catch (e) {
    throw new Error('蓝奏云登录失败，请稍后重试');
  }
  if (jStr(json, 'zt') !== '1') {
    const msg: string = jStr(json, 'msgs');
    throw new Error(msg.length > 0 ? msg : '蓝奏云账号或密码错误');
  }
  const msgs: string = jStr(json, 'msgs').trim();
  if (msgs.length > 0) {
    try {
      await jarGet(msgs, `${ACCOUNTS_ORIGIN}/`);
    } catch (e) {
      Logger.warn(TAG, `蓝奏云登录中转页获取失败：${JSON.stringify(e)}`);
    }
    // 再访问一次文件页：获取/固定 PHPSESSID（vei 与该会话绑定，后续 doupload 需同一会话）
    try {
      await jarGet(MYDISK_FILES_URL, MYDISK_URL);
    } catch (e) {
      Logger.warn(TAG, `蓝奏云文件页获取失败：${JSON.stringify(e)}`);
    }
  }
  const cookie: string = jarCookie(jar, 'pc.woozooo.com');
  if (!cookie.includes('ylogin') || !cookie.includes('phpdisk_info')) {
    throw new Error('蓝奏云登录未取得有效凭据，请稍后重试');
  }
  return cookie;
}

/** B1：从 mydisk.php 提取 uid / vei（对应 Kotlin fetchLoginParams） */
async function fetchLoginParams(cookie: string): Promise<LanzouLoginParams> {
  const headers: Record<string, string> = {
    'Cookie': cookie,
    'User-Agent': WEB_UA,
    'Referer': MYDISK_URL,
    'Origin': ORIGIN,
  };
  const resp: LanzouRawResp = await rawFollowGet(MYDISK_FILES_URL, headers);
  if (resp.code < 200 || resp.code >= 400) {
    throw new Error(MSG_LOGIN_EXPIRED);
  }
  const html: string = resp.body;
  const uidM: RegExpMatchArray | null = html.match(/uid['"]?\s*[=:]\s*['"]?(\d{1,20})/);
  const veiM: RegExpMatchArray | null = html.match(/vei['"]?\s*[=:]\s*['"]?([A-Za-z0-9_\-+/=]{1,256})/);
  if (uidM === null || veiM === null) {
    throw new Error(MSG_LOGIN_EXPIRED);
  }
  const params: LanzouLoginParams = { uid: uidM[1], vei: veiM[1] };
  return params;
}

/** 获取（或复用缓存）会话：凭证 → Cookie → uid/vei */
async function obtainSession(credential: string): Promise<LanzouSession> {
  const cached: LanzouSession | undefined = SESSIONS.get(credential);
  if (cached !== undefined) {
    return cached;
  }
  const trimmed: string = credential.trim();
  let cookie: string = '';
  let nickname: string = '蓝奏云用户';
  if (trimmed.includes('ylogin') && trimmed.includes('phpdisk_info')) {
    // 直接粘贴 Cookie（对应 Kotlin saveCookie 路径）
    cookie = trimmed;
  } else {
    const cred: LanzouKV = parseCredential(trimmed);
    cookie = await login(cred.k, cred.v);
    nickname = cred.k.length > 0 ? cred.k : nickname;
  }
  const params: LanzouLoginParams = await fetchLoginParams(cookie);
  const session: LanzouSession = {
    cookie: cookie,
    uid: params.uid,
    vei: params.vei,
    nickname: nickname,
  };
  SESSIONS.set(credential, session);
  return session;
}

// ---------------- 个人盘（doupload.php 系列） ----------------

/** doupload.php 统一请求（对应 Kotlin doupload）；allowEnd 时 zt==2 视为成功（列表结束） */
async function doupload(cookie: string, uid: string, vei: string, fields: LanzouKV[],
  allowEnd: boolean): Promise<Record<string, Object>> {
  const headers: Record<string, string> = {
    'Cookie': cookie,
    'User-Agent': WEB_UA,
    'Referer': MYDISK_URL,
    'Origin': ORIGIN,
    'X-Requested-With': 'XMLHttpRequest',
    'Content-Type': 'application/x-www-form-urlencoded',
  };
  const resp: LanzouRawResp = await rawOnce('POST', `${DOUPLOAD_URL}?uid=${uid}&vei=${vei}`, headers,
    formEncode(fields));
  if (resp.code === 401 || resp.code === 403) {
    throw new Error(MSG_LOGIN_EXPIRED);
  }
  let json: Record<string, Object>;
  try {
    json = JSON.parse(resp.body) as Record<string, Object>;
  } catch (e) {
    throw new Error('蓝奏云操作失败，请稍后重试');
  }
  const zt: number = numOf(json, 'zt', -1);
  if (zt === 1) {
    return json;
  }
  if (zt === 2 && allowEnd) {
    return json;
  }
  if (zt === 4) {
    throw new Error('蓝奏云操作过于频繁，请稍后重试');
  }
  if (zt === 9) {
    throw new Error(MSG_LOGIN_EXPIRED);
  }
  throw new Error(`蓝奏云操作失败（zt=${zt}）`);
}

/** 个人盘列目录：文件夹（task=47）+ 文件（task=5）合并（对应 Kotlin listCloudFiles） */
async function listCloudFiles(cookie: string, uid: string, vei: string, folderId: string): Promise<CloudFile[]> {
  const result: CloudFile[] = [];
  // 文件夹
  const folderJson: Record<string, Object> = await doupload(cookie, uid, vei, [
    { k: 'task', v: '47' },
    { k: 'folder_id', v: folderId },
  ], true);
  const folderArr: Array<Object> = jArr(folderJson['text']);
  for (const entry of folderArr) {
    const item: Record<string, Object> | undefined = jObj(entry);
    if (item === undefined) {
      continue;
    }
    const id: string = firstNonBlank([jStr(item, 'fol_id'), jStr(item, 'id')]);
    if (id.length === 0) {
      continue;
    }
    const folder: CloudFile = {
      fid: FOLDER_PREFIX + id,
      name: firstNonBlank([jStr(item, 'name'), jStr(item, 'name_all')]),
      size: 0,
      isDir: true,
      pickToken: '',
      modifyTime: jStr(item, 'time'),
    };
    result.push(folder);
  }
  // 文件（pg 翻页）
  const seen: Set<string> = new Set<string>();
  let pg: number = 1;
  while (pg <= MAX_FILE_PAGES) {
    const json: Record<string, Object> = await doupload(cookie, uid, vei, [
      { k: 'task', v: '5' },
      { k: 'folder_id', v: folderId },
      { k: 'pg', v: `${pg}` },
    ], true);
    const arr: Array<Object> = jArr(json['text']);
    if (arr.length === 0) {
      break;
    }
    let added: number = 0;
    for (const entry of arr) {
      const item: Record<string, Object> | undefined = jObj(entry);
      if (item === undefined) {
        continue;
      }
      const id: string = jStr(item, 'id');
      if (id.length === 0 || seen.has(id)) {
        continue;
      }
      seen.add(id);
      const f: CloudFile = {
        fid: FILE_PREFIX + id,
        name: firstNonBlank([jStr(item, 'name_all'), jStr(item, 'name')]),
        size: parseDisplaySize(jStr(item, 'size')),
        isDir: false,
        pickToken: '',
        modifyTime: jStr(item, 'time'),
      };
      result.push(f);
      added++;
    }
    if (added === 0) {
      throw new Error('蓝奏云文件分页重复，请重新打开目录');
    }
    pg++;
  }
  return result;
}

// ---------------- 匿名分享（取直链链路） ----------------

/** 提取 <title>（对应 Kotlin extractTitle） */
function extractTitle(html: string): string {
  const tm: RegExpMatchArray | null = html.match(/<title>([^<]*)<\/title>/);
  if (tm !== null) {
    const clean: string = tm[1].replace(' - 蓝奏云', '').replace('蓝奏云', '').trim();
    if (clean.length > 0 && !clean.includes('密码')) {
      return clean;
    }
  }
  const nm: RegExpMatchArray | null = html.match(/class=["']n["']>([^<]+)</);
  if (nm !== null) {
    return nm[1].trim();
  }
  const fm: RegExpMatchArray | null = html.match(/var\s+filename\s*=\s*['"]([^'"]+)['"]/);
  if (fm !== null) {
    return fm[1];
  }
  return '';
}

/** 读页面 JS 变量 `var/let/const x = '…'`（对应 Kotlin jsVar） */
function jsVar(html: string, name: string): string {
  const m: RegExpMatchArray | null =
    html.match(new RegExp(`(?:(?:var|let|const)\\s+)?${name}\\s*=\\s*['"]([^'"]*)['"]`));
  return m !== null ? m[1] : '';
}

/** 读 <input name=… value=…>（两种属性顺序兼容；对应 Kotlin inputValue） */
function inputValue(html: string, name: string): string {
  let m: RegExpMatchArray | null =
    html.match(new RegExp(`<input[^>]*name=["']${name}["'][^>]*value=["']([^"']*)["']`));
  if (m !== null) {
    return m[1];
  }
  m = html.match(new RegExp(`<input[^>]*value=["']([^"']*)["'][^>]*name=["']${name}["']`));
  return m !== null ? m[1] : '';
}

/** 分享页获取（对应 Kotlin fetchPageFollowingLanzou）：跳转限蓝奏域、acw 挑战重放、取消/频繁检测 */
async function fetchPageFollowingLanzou(url: string): Promise<string> {
  let current: string = url;
  const challenged: Set<string> = new Set<string>();
  for (let hop: number = 0; hop < 8; hop++) {
    const host: string = hostOf(current);
    const headers: Record<string, string> = { 'User-Agent': WEB_UA, 'Referer': current };
    const c: string = cookieHeaderOf(host);
    if (c.length > 0) {
      headers['Cookie'] = c;
    }
    const resp: LanzouRawResp = await rawOnce('GET', current, headers, '');
    if (resp.code >= 300 && resp.code < 400) {
      const loc: string = resp.location;
      if (loc.length === 0) {
        throw new Error('蓝奏云跳转过多，请稍后重试');
      }
      const next: string = absolutize(current, loc);
      const nextHost: string = hostOf(next);
      if (nextHost.length === 0 || !LANZOU_HOST_RE.test(nextHost)) {
        throw new Error('不是有效的蓝奏云分享链接');
      }
      current = next;
      continue;
    }
    const body: string = resp.body;
    if (body.length > MAX_SHARE_PAGE) {
      throw new Error('蓝奏云分享页过大，请稍后重试');
    }
    const challenge: string | null = lanzouChallengeCookie(body);
    if (challenge !== null) {
      if (challenged.has(host)) {
        throw new Error('蓝奏云需要人机验证，请稍后重试');
      }
      challenged.add(host);
      setCookieJar(host, 'acw_sc__v2', challenge);
      continue;
    }
    if (body.includes('文件已取消') || body.includes('不存在')) {
      throw new Error('蓝奏云分享不存在或已取消');
    }
    if (body.includes('请求过于频繁') || body.includes('稍后再试')) {
      throw new Error('蓝奏云操作过于频繁，请稍后重试');
    }
    return body;
  }
  throw new Error('蓝奏云跳转过多，请稍后重试');
}

/** 普通页面获取（对应 Kotlin fetchPage；跟随重定向） */
async function fetchPage(url: string, referer: string, extraCookie: string): Promise<string> {
  const headers: Record<string, string> = {
    'User-Agent': WEB_UA,
    'Referer': referer.length > 0 ? referer : url,
  };
  const c: string = mergedCookie(hostOf(url), extraCookie);
  if (c.length > 0) {
    headers['Cookie'] = c;
  }
  const resp: LanzouRawResp = await rawFollowGet(url, headers);
  if (resp.code < 200 || resp.code >= 400) {
    throw new Error('蓝奏云分享不存在或已取消');
  }
  return resp.body;
}

/** 表单 POST 原始体（对应 Kotlin formPostRaw；禁自动重定向） */
async function formPostRaw(url: string, fields: LanzouKV[], referer: string, origin: string,
  extraCookie: string): Promise<string> {
  const headers: Record<string, string> = {
    'User-Agent': WEB_UA,
    'Referer': referer,
    'Origin': origin,
    'X-Requested-With': 'XMLHttpRequest',
    'Content-Type': 'application/x-www-form-urlencoded',
  };
  const c: string = mergedCookie(hostOf(url), extraCookie);
  if (c.length > 0) {
    headers['Cookie'] = c;
  }
  const resp: LanzouRawResp = await rawOnce('POST', url, headers, formEncode(fields));
  if (resp.code === 429) {
    throw new Error('蓝奏云操作过于频繁，请稍后重试');
  }
  const body: string = resp.body;
  if (body.length > MAX_FORM_BODY) {
    throw new Error('蓝奏云解析服务响应过大，请稍后重试');
  }
  if ((resp.code < 200 || resp.code >= 400) && body.length === 0) {
    throw new Error(`蓝奏云解析服务异常（HTTP ${resp.code}）`);
  }
  return body;
}

/** ajax 响应业务校验（对应 Kotlin validateAjax） */
function validateAjax(json: Record<string, Object>): void {
  if (numOf(json, 'zt', 0) === 1) {
    return;
  }
  const inf: string = jStr(json, 'inf');
  if (inf.includes('密码') || inf.includes('提取码')) {
    throw new Error('蓝奏云提取码错误');
  }
  if (inf.includes('不存在') || inf.includes('取消') || inf.includes('过期') || inf.includes('删除')) {
    throw new Error('蓝奏云分享不存在或已取消');
  }
  if (inf.includes('频繁') || inf.includes('次数') || inf.includes('稍后')) {
    throw new Error('蓝奏云操作过于频繁，请稍后重试');
  }
  throw new Error('蓝奏云解析失败，请稍后重试');
}

/** 下载接口 URL 解析（对应 Kotlin resolveAjaxUrl）：脚本显式 → domain1/2 → 绝对地址 → 同源回退 */
function resolveAjaxUrl(html: string, origin: string, fileId: string, withPwd: boolean): string {
  let candidate: string = '';
  const fromScript: RegExpMatchArray | null = html.match(
    /['"]?url['"]?\s*:\s*['"]((?:\.\/)?[^'"]*ajax(?:m|file)\.php\?file=\d+[^'"]*)['"]/);
  if (fromScript !== null && fromScript[1].length > 0) {
    candidate = absolutize(origin, fromScript[1]);
  }
  if (candidate.length === 0) {
    const d1: string = jsVar(html, 'domain1');
    if (d1.includes('/ajax')) {
      candidate = d1;
    }
  }
  if (candidate.length === 0) {
    const d2: string = jsVar(html, 'domain2');
    if (d2.includes('/ajax')) {
      candidate = d2;
    }
  }
  if (candidate.length === 0) {
    const m: RegExpMatchArray | null =
      html.match(/https?:\/\/[^'"\s]+\/(?:ajaxm|ajaxfile)\.php\?file=\d+/);
    if (m !== null) {
      candidate = m[0];
    }
  }
  if (candidate.length > 0) {
    return candidate;
  }
  return withPwd ? `${origin}/ajaxfile.php?file=${fileId}` : `${origin}/ajaxm.php?file=${fileId}`;
}

/**
 * 解析页面里 `data : { … }` 形式的 JS 对象（对应 Kotlin dataObjects + jsProperties）：
 * 值可以是带引号字符串、数字，或同一页面里的 var 变量名。
 */
function dataObjects(html: string): Array<Map<string, string>> {
  const out: Array<Map<string, string>> = [];
  const re: RegExp = /\bdata\s*:\s*\{([^{}]*)\}/gs;
  let m: RegExpExecArray | null = re.exec(html);
  while (m !== null) {
    out.push(jsProperties(m[1], html));
    m = re.exec(html);
  }
  return out;
}

function jsProperties(source: string, page: string): Map<string, string> {
  const result: Map<string, string> = new Map<string, string>();
  const re: RegExp =
    /(?:['"]([A-Za-z_][\w]*)['"]|([A-Za-z_][\w]*))\s*:\s*('(?:\\.|[^'\\])*'|"(?:\\.|[^"\\])*"|[A-Za-z_][\w]*|\d+)/g;
  let m: RegExpExecArray | null = re.exec(source);
  while (m !== null) {
    const key: string = m[1].length > 0 ? m[1] : m[2];
    const raw: string = m[3];
    let value: string = '';
    if (raw.startsWith("'") || raw.startsWith('"')) {
      value = raw.substring(1, raw.length - 1);
    } else if (/^\d+$/.test(raw)) {
      value = raw;
    } else {
      // 变量引用：到同一页面的 var 定义里找（`sign: sign` 这种赋值）
      value = jsVar(page, raw);
    }
    if (value.length > 0) {
      result.set(key, value);
    }
    m = re.exec(source);
  }
  return result;
}

/** A1/A2：分享页解析（对应 Kotlin resolveShare 的单文件分享子集） */
async function resolveShare(shareUrl: string): Promise<LanzouSharePage> {
  const normalized: string = normalizeShareUrl(shareUrl);
  const html: string = await fetchPageFollowingLanzou(normalized);
  const uri: SimpleUri | undefined = parseUri(normalized);
  const origin: string = uri !== undefined ? `${uri.scheme}://${uri.host}` : normalized;
  const title: string = extractTitle(html);
  const needsPwd: boolean = html.includes('请输入密码') || html.includes('id="pwbox"') ||
    html.includes('input_password') || html.includes('密码不正确') ||
    html.includes('function down_p(');
  const isFolder: boolean = html.includes('filemoreajax') || html.includes('class="filemore"') ||
    html.includes('file_more');
  let fileId: string = '';
  let m: RegExpMatchArray | null = html.match(/(?:ajaxm|ajaxfile)\.php\?file=(\d+)/);
  if (m === null) {
    m = html.match(/name=["']file["']\s+value=["'](\d+)["']/);
  }
  if (m === null) {
    m = html.match(/file=(\d+)/);
  }
  if (m !== null) {
    fileId = m[1];
  }
  // 单文件分享的展示大小：从页面文本「文件大小：1.5 M」里读
  let displaySize: number = 0;
  const sizeM: RegExpMatchArray | null =
    html.match(/(?:文件大小|大小)\s*[:：]\s*([\d.]+)\s*([KMGT]?)(?:i?B)?/i);
  if (sizeM !== null) {
    displaySize = parseDisplaySize(`${sizeM[1]} ${sizeM[2]}`);
  }
  let shareId: string = '';
  if (uri !== undefined) {
    const trimmedPath: string = uri.path.startsWith('/') ? uri.path.substring(1) : uri.path;
    const segs: string[] = trimmedPath.split('/');
    shareId = segs.length > 0 ? segs[segs.length - 1] : trimmedPath;
  }
  let singleFile: CloudFile | undefined = undefined;
  if (!isFolder) {
    singleFile = {
      fid: shareId,
      name: title,
      size: displaySize,
      isDir: false,
      pickToken: '',
      modifyTime: '',
    };
  }
  const page: LanzouSharePage = {
    shareUrl: normalized,
    baseUrl: origin,
    title: title.length > 0 ? title : '蓝奏分享',
    needsPwd: needsPwd,
    fileId: fileId,
    html: html,
    singleFile: singleFile,
  };
  return page;
}

/** HEAD 探测（对应 Kotlin headRequest；合并 down_ip 与挑战 Cookie） */
async function headRequest(url: string, shareOrigin: string): Promise<LanzouHead> {
  const headers: Record<string, string> = {
    'User-Agent': WEB_UA,
    'Referer': `${shareOrigin}/`,
  };
  const c: string = mergedCookie(hostOf(url), DOWN_IP_COOKIE);
  if (c.length > 0) {
    headers['Cookie'] = c;
  }
  const resp: LanzouRawResp = await rawOnce('HEAD', url, headers, '');
  let size: number = 0;
  const cr: string = resp.contentRange;
  if (cr.length > 0) {
    size = parseLongValue(cr.substring(cr.lastIndexOf('/') + 1));
  } else if (resp.code === 200) {
    size = resp.contentLength;
  }
  const head: LanzouHead = {
    code: resp.code,
    location: resp.location,
    size: size,
    contentType: resp.contentType,
  };
  return head;
}

/** GET Range 探测（对应 Kotlin rangeProbe） */
async function rangeProbe(url: string, shareOrigin: string): Promise<number> {
  const headers: Record<string, string> = {
    'User-Agent': WEB_UA,
    'Referer': `${shareOrigin}/`,
    'Range': 'bytes=0-8191',
  };
  const c: string = mergedCookie(hostOf(url), DOWN_IP_COOKIE);
  if (c.length > 0) {
    headers['Cookie'] = c;
  }
  const resp: LanzouRawResp = await rawOnce('GET', url, headers, '');
  const cr: string = resp.contentRange;
  if (cr.length > 0) {
    return parseLongValue(cr.substring(cr.lastIndexOf('/') + 1));
  }
  return 0;
}

/** GET 文本（对应 Kotlin httpGetText；合并 down_ip Cookie） */
async function httpGetText(url: string, referer: string): Promise<string> {
  const headers: Record<string, string> = {
    'User-Agent': WEB_UA,
    'Referer': referer,
  };
  const c: string = mergedCookie(hostOf(url), DOWN_IP_COOKIE);
  if (c.length > 0) {
    headers['Cookie'] = c;
  }
  const resp: LanzouRawResp = await rawFollowGet(url, headers);
  return resp.body;
}

/** A6：提交「验证并下载」，返回新的直链 URL（空串代表页面无可提交参数；对应 Kotlin submitVerify） */
async function submitVerify(nodeUrl: string, html: string): Promise<string> {
  const uri: SimpleUri | undefined = parseUri(nodeUrl);
  if (uri === undefined) {
    return '';
  }
  // 新版确认页：data : { 'file':'<base64>','el':el,'sign':'<base64>' }
  let dataSeg: string = '';
  const re: RegExp = /data\s*:\s*\{([^{}]*(?:\{[^{}]*\}[^{}]*)*)\}/gs;
  let m: RegExpExecArray | null = re.exec(html);
  while (m !== null) {
    if (m[1].includes("'file'") || m[1].includes('"file"')) {
      dataSeg = m[1];
      break;
    }
    m = re.exec(html);
  }
  let file: string = '';
  if (dataSeg.length > 0) {
    const fm: RegExpMatchArray | null = dataSeg.match(/['"]?file['"]?\s*:\s*['"]([^'"]+)['"]/);
    if (fm !== null) {
      file = fm[1];
    }
  }
  if (file.length === 0) {
    const fm: RegExpMatchArray | null = html.match(/name=["']file["'][^>]*value=["']([^"']+)["']/);
    if (fm !== null) {
      file = fm[1];
    }
  }
  if (file.length === 0) {
    return '';
  }
  let signValue: string = '';
  if (dataSeg.length > 0) {
    const sm: RegExpMatchArray | null = dataSeg.match(/['"]?sign['"]?\s*:\s*['"]([^'"]+)['"]/);
    if (sm !== null) {
      signValue = sm[1];
    }
  }
  if (signValue.length === 0) {
    signValue = jsVar(html, 'sign');
  }
  if (signValue.length === 0) {
    signValue = inputValue(html, 'sign');
  }
  if (signValue.length === 0) {
    return '';
  }
  // 节点页面 2 秒后才显示按钮，需等同样时长再提交
  await delay(2000);
  const ajaxUrl: string = `${uri.scheme}://${uri.host}/ajax.php`;
  let body: string = '';
  try {
    body = await formPostRaw(ajaxUrl, [
      { k: 'file', v: file },
      { k: 'el', v: '2' },
      { k: 'sign', v: signValue },
    ], nodeUrl, `${uri.scheme}://${uri.host}`, '');
  } catch (e) {
    throw new Error('蓝奏云验证服务不可用，请稍后重试');
  }
  let json: Record<string, Object>;
  try {
    json = JSON.parse(body) as Record<string, Object>;
  } catch (e) {
    throw new Error('蓝奏云验证服务不可用，请稍后重试');
  }
  const zt: number = numOf(json, 'zt', 0);
  const u: string = jStr(json, 'url');
  if (zt !== 1 || u.length === 0) {
    // zt!=1 时 url 字段承载错误文案（如「验证码错误」）
    throw new Error(u.length > 0 ? u : '蓝奏云需要人机验证，请稍后重试');
  }
  if (u === '?SignError') {
    throw new Error('蓝奏云验证已过期，请重新获取链接');
  }
  return u;
}

/** 直链探测与验证（对应 Kotlin probeAndVerify）：3xx 跟随、html 挑战/验证页处理、Range 兜底 */
async function probeAndVerify(jump: string, shareOrigin: string): Promise<LanzouProbe> {
  let url: string = jump;
  // 下载节点要求注入 down_ip=1 Cookie（文档 §A4）
  setCookieJar(hostOf(jump), 'down_ip', '1');
  const confirmedHosts: Set<string> = new Set<string>();
  const challenges: Set<string> = new Set<string>();
  const visited: Set<string> = new Set<string>();
  for (let i: number = 0; i < 8; i++) {
    const uri: SimpleUri | undefined = parseUri(url);
    if (uri === undefined) {
      throw new Error('蓝奏云下载地址不可用');
    }
    const host: string = uri.host;
    if (visited.has(url)) {
      throw new Error('蓝奏云下载地址循环跳转');
    }
    visited.add(url);
    const head: LanzouHead = await headRequest(url, shareOrigin);
    if (head.code >= 300 && head.code < 400) {
      if (head.location.length === 0) {
        throw new Error('蓝奏云下载地址不可用');
      }
      url = absolutize(`${uri.scheme}://${uri.host}`, head.location);
      continue;
    }
    if (head.code === 200 || head.code === 206) {
      const size: number = head.size;
      const isHtml: boolean = head.contentType.includes('text/html');
      if (isHtml) {
        const body: string = await httpGetText(url, shareOrigin);
        // 下载节点可能先返回 acw_sc__v2 人机校验页：计算 Cookie 后重放
        const challenge: string | null = lanzouChallengeCookie(body);
        if (challenge !== null) {
          if (challenges.has(host)) {
            throw new Error('蓝奏云需要人机验证，请稍后重试');
          }
          challenges.add(host);
          setCookieJar(host, 'acw_sc__v2', challenge);
          // 带 Cookie 重放的是同一个 URL：先从「已访问」摘掉，避免误判循环跳转
          visited.delete(url);
          continue;
        }
        if (body.includes('验证并下载')) {
          if (!confirmedHosts.has(host)) {
            confirmedHosts.add(host);
            const verified: string = await submitVerify(url, body);
            if (verified.length > 0) {
              url = verified;
              continue;
            }
          }
          throw new Error('蓝奏云需要人机验证，请稍后重试');
        }
        throw new Error('蓝奏云下载页异常，请稍后重试');
      }
      // HEAD 未给大小：回退 GET Range
      if (size <= 0) {
        const fallback: number = await rangeProbe(url, shareOrigin);
        if (fallback > 0) {
          const probe: LanzouProbe = { url: url, size: fallback };
          return probe;
        }
      }
      const probe: LanzouProbe = { url: url, size: size };
      return probe;
    }
    if (head.code === 403 || head.code === 404 || head.code === 410) {
      throw new Error('蓝奏云下载地址已失效');
    }
    if (head.code === 429) {
      throw new Error('蓝奏云下载过于频繁，请稍后重试');
    }
    const fallback: number = await rangeProbe(url, shareOrigin);
    if (fallback > 0) {
      const probe: LanzouProbe = { url: url, size: fallback };
      return probe;
    }
    throw new Error('蓝奏云下载地址不可用');
  }
  throw new Error('蓝奏云下载地址不可用');
}

/** A2-A6：分享文件下载直链（对应 Kotlin getShareDownloadLink） */
async function getShareDownloadLink(page: LanzouSharePage, file: CloudFile,
  pwd: string): Promise<CloudDownloadLink> {
  const origin: string = page.baseUrl;
  // ★ 文件夹分享的成员：落地页里没有该文件的下载参数，必须先用成员自己的地址
  //（listShareFolder 存在 pickToken 里的 `iXXXX?...`）二次落地再取参。
  const memberUrl: string = file.pickToken;
  let referer: string = memberUrl.length > 0 ? memberUrl : page.shareUrl;
  let html: string = memberUrl.length > 0 ? await fetchPageFollowingLanzou(memberUrl) : page.html;
  // A2：同源 iframe 下载页（从当前落地页里取，成员页也走同一套）
  const iframeM: RegExpMatchArray | null = html.match(/<iframe[^>]+src=["']([^"']+)["']/);
  if (iframeM !== null) {
    const iframeSrc: string = absolutize(origin, iframeM[1]);
    const iframeUri: SimpleUri | undefined = parseUri(iframeSrc);
    const refererUri: SimpleUri | undefined = parseUri(referer);
    if (iframeUri !== undefined && refererUri !== undefined &&
      iframeUri.host.toLowerCase() === refererUri.host.toLowerCase()) {
      html = await fetchPage(iframeSrc, referer, '');
      referer = iframeSrc;
    } else if (iframeUri !== undefined) {
      throw new Error('蓝奏云下载页异常，请稍后重试');
    }
  }
  let fileId: string = page.fileId;
  if (fileId.length === 0) {
    let m: RegExpMatchArray | null = html.match(/(?:ajaxm|ajaxfile)\.php\?file=(\d+)/);
    if (m === null) {
      m = html.match(/file=(\d+)/);
    }
    if (m === null) {
      throw new Error('蓝奏云解析失败，请稍后重试');
    }
    fileId = m[1];
  }
  // A3：取下载参数。是否走「带密码」分支要看页面本身要不要提取码，不能只看用户填没填
  const passwordRequired: boolean = page.needsPwd || html.includes('function down_p(');
  if (passwordRequired && pwd.length === 0) {
    throw new Error('蓝奏云分享需要提取码');
  }
  const withPwd: boolean = passwordRequired && pwd.length > 0;
  const ajaxUrl: string = resolveAjaxUrl(html, origin, fileId, withPwd);
  // 新版把参数放在 data:{action:'downprocess',sign:…} 里，旧版才是 var sign / wp_sign
  let downData: Map<string, string> | undefined = undefined;
  const objs: Array<Map<string, string>> = dataObjects(html);
  for (let i: number = objs.length - 1; i >= 0; i--) {
    const sign: string = objs[i].get('sign') ?? '';
    if ((objs[i].get('action') ?? '') === 'downprocess' && sign.length > 0) {
      downData = objs[i];
      break;
    }
  }
  let signValue: string = downData !== undefined ? downData.get('sign') ?? '' : '';
  if (signValue.length === 0) {
    signValue = jsVar(html, 'wp_sign');
  }
  if (signValue.length === 0) {
    signValue = jsVar(html, 'sign');
  }
  if (signValue.length === 0) {
    signValue = inputValue(html, 'sign');
  }
  if (signValue.length === 0) {
    throw new Error('蓝奏云缺少下载参数，请稍后重试');
  }
  const fields: LanzouKV[] = [
    { k: 'action', v: 'downprocess' },
    { k: 'sign', v: signValue },
  ];
  if (withPwd) {
    fields.push({ k: 'p', v: pwd });
    fields.push({ k: 'kd', v: '1' });
  } else {
    // 无密码协议：signs/websignkey 来自 ajaxdata（或 data 对象），websign 原样透传，kd 固定 1。
    // key 为空时服务端必拒 —— 直接报「缺少下载参数」，别把空 key 发出去换一个看不懂的失败。
    const ajaxData: string = jsVar(html, 'ajaxdata').length > 0 ? jsVar(html, 'ajaxdata') :
      downData !== undefined ? downData.get('signs') ?? '' : '';
    let key: string = downData !== undefined ? downData.get('websignkey') ?? '' : '';
    if (key.length === 0) {
      if (ajaxData.length > 0) {
        key = ajaxData;
      } else {
        key = jsVar(html, 'websignkey');
      }
      if (key.length === 0) {
        key = inputValue(html, 'websignkey');
      }
    }
    if (key.length === 0) {
      throw new Error('蓝奏云缺少下载参数，请稍后重试');
    }
    if (ajaxData.length > 0) {
      fields.push({ k: 'signs', v: ajaxData });
    }
    fields.push({ k: 'websignkey', v: key });
    const websign: string = downData !== undefined ? downData.get('websign') ?? '' : '';
    fields.push({ k: 'websign', v: websign.length > 0 ? websign : jsVar(html, 'websign') });
    fields.push({ k: 'kd', v: '1' });
    fields.push({ k: 'ves', v: '1' });
  }
  const ajaxBody: string = await formPostRaw(ajaxUrl, fields, referer, origin, '');
  let ajaxJson: Record<string, Object>;
  try {
    ajaxJson = JSON.parse(ajaxBody) as Record<string, Object>;
  } catch (e) {
    if (ajaxBody.trimStart().startsWith('<')) {
      throw new Error('蓝奏云返回验证页，请稍后重试');
    }
    throw new Error('蓝奏云解析服务异常，请稍后重试');
  }
  validateAjax(ajaxJson);
  const dom: string = jStr(ajaxJson, 'dom');
  const rel: string = jStr(ajaxJson, 'url');
  if (dom.length === 0 || rel.length === 0 || rel.startsWith('/') || rel.includes('://')) {
    throw new Error('蓝奏云解析失败，请稍后重试');
  }
  const domUri: SimpleUri | undefined = parseUri(dom);
  if (domUri === undefined) {
    throw new Error('蓝奏云解析失败，请稍后重试');
  }
  const jump: string = `${domUri.scheme}://${domUri.host}/file/${rel}`;
  const probe: LanzouProbe = await probeAndVerify(jump, origin);
  const headers: Record<string, string> = {
    'User-Agent': WEB_UA,
    'Referer': `${origin}/`,
  };
  const link: CloudDownloadLink = {
    url: probe.url,
    fileName: file.name.length > 0 ? file.name : jStr(ajaxJson, 'inf'),
    size: probe.size,
    headers: headers,
  };
  return link;
}

/** 分享链接组装（对应 Kotlin buildShareInfo） */
function buildShareInfo(raw: string, domain: string, pwd: string): LanzouShareInfo {
  let base: string = 'https://pan.lanzoui.com';
  if (domain.length > 0) {
    base = domain.includes('://') ? domain : `https://${domain}`;
  }
  let url: string = raw;
  if (!raw.includes('://')) {
    const uri: SimpleUri | undefined = parseUri(base);
    const origin: string = uri !== undefined ? `${uri.scheme}://${uri.host}` : base;
    url = `${origin}/${raw.replace(/^\/+/, '')}`;
  }
  const info: LanzouShareInfo = { shareUrl: url, passcode: pwd };
  return info;
}

/** B10：获取文件分享链接（task=22） */
async function createFileShare(session: LanzouSession, fileId: string): Promise<LanzouShareInfo> {
  const json: Record<string, Object> = await doupload(session.cookie, session.uid, session.vei, [
    { k: 'task', v: '22' },
    { k: 'file_id', v: fileId },
  ], false);
  const info: Record<string, Object> | undefined = jObj(json['info']);
  if (info === undefined) {
    throw new Error('蓝奏云未返回分享链接');
  }
  return buildShareInfo(jStr(info, 'f_id'), jStr(info, 'is_newd'), jStr(info, 'pwd'));
}

/**
 * 个人盘文件下载（对应 Kotlin getPersonalDownloadLink）：
 * 蓝奏云文档未提供个人盘直链接口——先用 task=22 生成该文件的分享链接，
 * 再走匿名分享的下载链路取直链。
 */
async function personalDownloadLink(session: LanzouSession, file: CloudFile,
  fileId: string): Promise<CloudDownloadLink> {
  const share: LanzouShareInfo = await createFileShare(session, fileId);
  const page: LanzouSharePage = await resolveShare(share.shareUrl);
  let target: CloudFile | undefined = page.singleFile;
  if (target === undefined) {
    target = {
      fid: page.shareUrl,
      name: file.name,
      size: 0,
      isDir: false,
      pickToken: '',
      modifyTime: '',
    };
  }
  return await getShareDownloadLink(page, target, share.passcode);
}

// ---------------- Provider ----------------

export function makeLanzouProvider(): CloudProviderClient {
  /** 去掉 id 的 d: / f: 前缀（rootId 或目录条目透传时可能带前缀） */
  const stripPrefix = (id: string, prefix: string): string => {
    return id.startsWith(prefix) ? id.substring(prefix.length) : id;
  };

  const client: CloudProviderClient = {
    kind: CloudKind.LANZOU,
    title: CloudKind.title(CloudKind.LANZOU),

    // 真实校验：强制重新走登录/取参一轮，返回昵称（账号名或粘贴 Cookie 的占位）
    validate: async (credential: string): Promise<string> => {
      SESSIONS.delete(credential);
      const session: LanzouSession = await obtainSession(credential);
      return session.nickname;
    },

    rootId: (): string => ROOT_FOLDER_ID,

    // 对应 Kotlin listCloudFiles：task=47 文件夹 + task=5 文件翻页；登录失效自动重登一次
    listDir: async (credential: string, dirId: string): Promise<CloudFile[]> => {
      const folderId: string = stripPrefix(dirId, FOLDER_PREFIX);
      const attempt = async (): Promise<CloudFile[]> => {
        const session: LanzouSession = await obtainSession(credential);
        return await listCloudFiles(session.cookie, session.uid, session.vei, folderId);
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

    // 对应 Kotlin getPersonalDownloadLink：task=22 生成分享 → 匿名链路取直链；登录失效自动重登一次
    getDownloadLink: async (credential: string, file: CloudFile): Promise<CloudDownloadLink> => {
      const fileId: string = stripPrefix(file.fid, FILE_PREFIX);
      const attempt = async (): Promise<CloudDownloadLink> => {
        const session: LanzouSession = await obtainSession(credential);
        return await personalDownloadLink(session, file, fileId);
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

/** 蓝奏云登录入口：账密凭证（「账号:密码」）或粘贴 Cookie（须含 ylogin 与 phpdisk_info） */
export const LANZOU_SPEC: ProviderSpec = {
  kind: CloudKind.LANZOU,
  title: CloudKind.title(CloudKind.LANZOU),
  loginUrl: 'https://pc.woozooo.com',
  cookieDomain: 'https://pc.woozooo.com',
  credentialType: CredentialType.TOKEN,
  isPlausible: (c: string): boolean =>
    c.length > 0 && (c.includes(':') || (c.includes('ylogin') && c.includes('phpdisk_info'))),
};
