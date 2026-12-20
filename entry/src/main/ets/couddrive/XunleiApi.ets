import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { CloudFile, CloudDownloadLink, CloudKind, CredentialType, ProviderSpec } from './CloudTypes';
import { CloudHttp, CloudHttpResult, jObj, jArr, jStr, jNum } from './CloudHttp';
import { CloudProviderClient } from './CloudProviders';
import { Logger } from '../common/Logger';

/**
 * 迅雷网盘 API（移植自 Kotlin XunleiApi / XunleiWebCredential 的
 * 「个人盘浏览 + 取直链」子集）：
 *  - 凭证：网页登录（pan.xunlei.com）localStorage 的 token JSON（含 access_token /
 *    refresh_token / device_id / captcha_token），也兼容裸 access_token 粘贴；
 *  - pan 请求：Bearer + X-Device-Id + X-Captcha-Token（网页通道 captcha 本地 9 盐签名
 *    换取，被拒回退 App 通道 10 盐，对应 Kotlin webCaptchaRefresher → initPanCaptcha）；
 *  - 直链：GET /drive/v1/files/{id} → links["application/octet-stream"].url（签名 URL，
 *    下载必须用官方 App UA，浏览器 UA 会被 CDN 降级）。
 */

const TAG: string = 'XunleiApi';

const AUTH_BASE: string = 'https://xluser-ssl.xunlei.com';
const PAN_BASE: string = 'https://api-pan.xunlei.com';
const FILES_URL: string = `${PAN_BASE}/drive/v1/files`;
const CAPTCHA_INIT_URL: string = `${AUTH_BASE}/v1/shield/captcha/init`;
const TOKEN_URL: string = `${AUTH_BASE}/v1/auth/token`;

/** 网页版 OAuth client_id（pan.xunlei.com 抓包，与 App 端不同，刷新不带 client_secret） */
const WEB_CLIENT_ID: string = 'Xqp0kJBXWhwaTpB6';
const WEB_CLIENT_VERSION: string = '1.93.10';
const WEB_SIGN_HOST: string = 'pan.xunlei.com';

/** App 端凭据（官方 app 抓包，captcha_sign 的 App 通道用） */
const APP_CLIENT_ID: string = 'Xp6vsxz_7IYVw2BB';
const APP_CLIENT_VERSION: string = '8.31.0.9726';
const APP_PACKAGE_NAME: string = 'com.xunlei.downloadprovider';

/** 网页 captcha_sign 的 9 条盐，顺序敏感（来自网页版 public-key 链，约 20 天轮换） */
const WEB_CAPTCHA_SALTS: string[] = [
  'DVM8BRQfJWDsIE0JbH5GCUM0z0jU1yGymBTj4Eyloazv1F+w0G7ig',
  'T',
  'a1fUxfjOO1/dW++DpGupRgw9P93L',
  'aktKbp+/lQc3MvlMHIupt65LjAgJOL6ttMFvTKK+7+WKubSf9rT',
  'SB/ne9FQUnQmWz4Wuv9KqKfGOBOCUubpHpECxOHfD4hNoMclYA2Yq',
  'sOZFBQ8IMFy3OFjAIf/eA65iqFvS9TIKzLyrhiT6',
  'ZhJdLgL7MGh2GanboB0yk',
  'Osf',
  'v',
];

/** App 通道 captcha 盐（10 个，alist 源码确认） */
const APP_CAPTCHA_SALTS: string[] = [
  '9uJNVj/wLmdwKrJaVj/omlQ',
  'Oz64Lp0GigmChHMf/6TNfxx7O9PyopcczMsnf',
  'Eb+L7Ce+Ej48u',
  'jKY0',
  'ASr0zCl6v8W4aidjPK5KHd1Lq3t+vBFf41dqv5+fnOd',
  'wQlozdg6r1qxh0eRmt3QgNXOvSZO6q/GXK',
  'gmirk+ciAvIgA/cxUUCema47jr/YToixTT+Q6O',
  '5IiCoM9B1/788ntB',
  'P07JH0h6qoM6TSUAK2aL9T5s2QBVeY9JWvalf',
  '+oK0AN',
];

/** 官方 App UA（下载直链必须用：浏览器 UA 会被 CDN 降级成整文件 200） */
const APP_UA: string =
  'ANDROID-com.xunlei.downloadprovider/8.31.0.9726 netWorkType/5G appid/40 ' +
  'deviceName/Xiaomi_M2004j7ac deviceModel/M2004J7AC OSVersion/12 protocolVersion/301 ' +
  'platformVersion/10 sdkVersion/512000 Oauth2Client/0.9 (Linux 4_14_186-perf-gddfs8vbb238b) (JAVA 0)';

/** 浏览器 UA（Web 端 pan 请求） */
const WEB_UA: string = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36';

/** 网页 token 刷新用的桌面 UA（必须配套同步 Sec-CH-UA 系列头） */
const DESKTOP_UA: string =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
const DESKTOP_SEC_CH_UA: string = '"Google Chrome";v="131", "Chromium";v="131", "Not_A Brand";v="24"';
const DESKTOP_SEC_CH_UA_MOBILE: string = '?0';
const DESKTOP_SEC_CH_UA_PLATFORM: string = '"Windows"';

const TOKEN_RE: RegExp = /^[A-Za-z0-9._~+/=-]+$/;
const CONTROL_RE: RegExp = /[\x00-\x1f\x7f]/;

/** 解析后的迅雷凭证（网页 localStorage JSON / 裸 token） */
interface XunleiCredential {
  accessToken: string;
  refreshToken: string;
  deviceId: string;
  captchaToken: string;
  userId: string;
  nickname: string;
}

/** 一次 captcha/init 的结果：token + 过期时间（网页 token 只有 300s，必须带过期时间） */
interface XunleiCaptcha {
  token: string;
  expiresAtMs: number;
}

// 模块级缓存（单槽，按原始凭证串隔离多账号；进程内有效，不入库）
let gDeviceId: string = '';
let gAccessCredKey: string = '';
let gAccessCache: string = '';
let gRefreshCache: string = '';
let gCaptchaCredKey: string = '';
let gCaptchaToken: string = '';
let gCaptchaExpire: number = 0;

/** MD5 十六进制摘要（captcha_sign 计算；对应 Kotlin md5Hex） */
async function md5Hex(input: string): Promise<string> {
  const encoder: util.TextEncoder = new util.TextEncoder();
  const bytes: Uint8Array = encoder.encodeInto(input);
  const md: cryptoFramework.Md = cryptoFramework.createMd('MD5');
  await md.update({ data: bytes });
  const digest: cryptoFramework.DataBlob = await md.digest();
  let out: string = '';
  for (let i: number = 0; i < digest.data.length; i++) {
    const h: string = digest.data[i].toString(16);
    out += h.length === 1 ? `0${h}` : h;
  }
  return out;
}

/** token 合法性：长度 16~16384、JWT/Base64 字符集、非占位串（与网页侧 validToken 一致） */
function isValidToken(value: string): boolean {
  return value.length >= 16 && value.length <= 16384 &&
    TOKEN_RE.test(value) && value !== 'null' && value !== 'undefined';
}

/** 设备 ID：进程内生成一次的 32 位 hex（对应 Kotlin XunleiDeviceFingerprint） */
function ensureDeviceId(): string {
  if (gDeviceId.length > 0) {
    return gDeviceId;
  }
  try {
    const rand: cryptoFramework.Random = cryptoFramework.createRandom();
    const bytes: Uint8Array = rand.generateRandomSync(16).data;
    let out: string = '';
    for (let i: number = 0; i < bytes.length; i++) {
      const h: string = bytes[i].toString(16);
      out += h.length === 1 ? `0${h}` : h;
    }
    gDeviceId = out;
  } catch (e) {
    gDeviceId = Date.now().toString(16).padStart(16, '0') + 'yunx0000';
  }
  return gDeviceId;
}

/** 从对象里按候选键取第一个非空干净字符串（数字也接受） */
function pickField(obj: Record<string, Object>, keys: string[]): string {
  for (const key of keys) {
    const raw: Object | undefined = obj[key];
    if (raw === undefined || raw === null) {
      continue;
    }
    const s: string = typeof raw === 'string' ? raw : (typeof raw === 'number' ? String(raw) : '');
    const t: string = s.trim();
    if (t.length === 0 || t === 'null' || t === 'undefined' || CONTROL_RE.test(t)) {
      continue;
    }
    return t;
  }
  return '';
}

/**
 * 解析凭证（对应 Kotlin XunleiWebCredential.parse）：
 * 支持整段 JSON（localStorage 原文）、引号包裹的 JSON 字符串、裸 access_token（可带 Bearer 前缀）；
 * 兼容嵌套包装（credentials/token/data，最多两层）与 snake/camel 两种键名。
 */
function parseCredential(credential: string): XunleiCredential {
  const out: XunleiCredential = {
    accessToken: '', refreshToken: '', deviceId: '', captchaToken: '', userId: '', nickname: '',
  };
  let text: string = credential.trim();
  if (text.length === 0) {
    return out;
  }
  // 外层是 JSON 字符串字面量时还原内容
  if (text.startsWith('"')) {
    try {
      text = String(JSON.parse(text)).trim();
    } catch (e) {
      // 还原失败按原文处理
    }
  }
  // 裸 token（手动粘贴 access_token 兜底）
  if (!text.startsWith('{')) {
    const bare: string = text.replace(/^Bearer\s+/, '').trim();
    if (isValidToken(bare)) {
      out.accessToken = bare;
    }
    return out;
  }
  try {
    let obj: Record<string, Object> | undefined = jObj(JSON.parse(text) as Object);
    for (let depth: number = 0; depth < 2; depth++) {
      if (obj === undefined) {
        break;
      }
      if (obj['access_token'] !== undefined || obj['accessToken'] !== undefined ||
        obj['refresh_token'] !== undefined || obj['refreshToken'] !== undefined) {
        break;
      }
      obj = jObj(obj['credentials']) ?? jObj(obj['token']) ?? jObj(obj['data']);
    }
    if (obj !== undefined) {
      out.accessToken = pickField(obj, ['access_token', 'accessToken']);
      out.refreshToken = pickField(obj, ['refresh_token', 'refreshToken']);
      out.deviceId = pickField(obj, ['device_id', 'deviceId']);
      out.captchaToken = pickField(obj, ['captcha_token', 'captchaToken']);
      out.userId = pickField(obj, ['user_id', 'userId', 'sub']);
      out.nickname = pickField(obj, ['nick_name', 'nickname', 'name', 'user_name']);
    }
  } catch (e) {
    // 非 JSON / 结构异常：留空，由上层报「无有效凭证」
  }
  // 中间态垃圾值不当作登录态（与 Kotlin fieldsFrom 的 token 校验一致）
  if (out.accessToken.length > 0 && !isValidToken(out.accessToken)) {
    out.accessToken = '';
  }
  if (out.refreshToken.length > 0 && !isValidToken(out.refreshToken)) {
    out.refreshToken = '';
  }
  if (!isValidToken(out.captchaToken)) {
    out.captchaToken = '';
  }
  return out;
}

/** 网页通道 captcha_sign：raw = client_id+version+host+device_id+ts → 9 层 md5(raw+salt)，前缀 "1." */
async function webCaptchaSign(deviceId: string, tsMs: number): Promise<string> {
  let h: string = WEB_CLIENT_ID + WEB_CLIENT_VERSION + WEB_SIGN_HOST + deviceId + String(tsMs);
  for (const salt of WEB_CAPTCHA_SALTS) {
    h = await md5Hex(h + salt);
  }
  return `1.${h}`;
}

/** App 通道 captcha_sign：raw = client_id+version+package_name+device_id+ts → 10 层 md5(raw+salt) */
async function appCaptchaSign(deviceId: string, tsMs: string): Promise<string> {
  let h: string = APP_CLIENT_ID + APP_CLIENT_VERSION + APP_PACKAGE_NAME + deviceId + tsMs;
  for (const salt of APP_CAPTCHA_SALTS) {
    h = await md5Hex(h + salt);
  }
  return `1.${h}`;
}

/** 网页通道 captcha/init（对应 Kotlin initWebCaptcha）：本地签名换 token，失败返回 undefined */
async function initWebCaptcha(deviceId: string, action: string, userId: string): Promise<XunleiCaptcha | undefined> {
  try {
    const ts: number = Date.now();
    const sign: string = await webCaptchaSign(deviceId, ts);
    const meta: Record<string, Object> = {
      'username': '',
      'phone_number': '',
      'email': '',
      'package_name': WEB_SIGN_HOST,
      'client_version': WEB_CLIENT_VERSION,
      'captcha_sign': sign,
      'timestamp': String(ts),
      'user_id': userId,
    };
    const body: Record<string, Object> = {
      'client_id': WEB_CLIENT_ID,
      'action': action,
      'device_id': deviceId,
      'meta': meta as Object,
    };
    const headers: Record<string, string> = {
      'Accept': '*/*',
      'Content-Type': 'text/plain;charset=UTF-8',
      'Origin': 'https://pan.xunlei.com',
      'Referer': 'https://pan.xunlei.com/',
      'User-Agent': WEB_UA,
    };
    const resp: CloudHttpResult = await CloudHttp.request('POST', CAPTCHA_INIT_URL, headers, JSON.stringify(body));
    const json: Record<string, Object> = JSON.parse(resp.body) as Record<string, Object>;
    const token: string = jStr(json, 'captcha_token');
    if (resp.code >= 200 && resp.code < 400 && token.length > 0) {
      // 与网页一致：提前 30s 视为过期，避免踩在边界上刚好失效
      let ttl: number = jNum(json, 'expires_in');
      if (ttl < 1) {
        ttl = 300;
      }
      const cap: XunleiCaptcha = { token: token, expiresAtMs: Date.now() + ttl * 1000 - 30000 };
      return cap;
    }
    Logger.warn(TAG, `网页通道 captcha/init 失败 code=${resp.code} err=${jStr(json, 'error')}`);
  } catch (e) {
    Logger.warn(TAG, `网页通道 captcha/init 异常 ${JSON.stringify(e)}`);
  }
  return undefined;
}

/** App 通道 captcha/init（对应 Kotlin initPanCaptcha）：10 盐签名，作为网页通道被拒后的兜底 */
async function initAppCaptcha(deviceId: string, action: string, userId: string): Promise<XunleiCaptcha | undefined> {
  try {
    const ts: string = Date.now().toString();
    const sign: string = await appCaptchaSign(deviceId, ts);
    const meta: Record<string, Object> = {
      'client_version': APP_CLIENT_VERSION,
      'package_name': APP_PACKAGE_NAME,
      'timestamp': ts,
      'captcha_sign': sign,
      'user_id': userId,
    };
    const body: Record<string, Object> = {
      'client_id': APP_CLIENT_ID,
      'action': action,
      'device_id': deviceId,
      'redirect_uri': 'xlaccsdk01://xunlei.com/callback?state=harbor',
      'meta': meta as Object,
      'captcha_token': '',
    };
    const headers: Record<string, string> = {
      'User-Agent': APP_UA,
      'Accept': 'application/json;charset=UTF-8',
      'Content-Type': 'application/json',
      'X-Client-Id': APP_CLIENT_ID,
      'X-Device-Id': deviceId,
      'X-Client-Version': APP_CLIENT_VERSION,
    };
    const resp: CloudHttpResult = await CloudHttp.request('POST', CAPTCHA_INIT_URL, headers, JSON.stringify(body));
    const json: Record<string, Object> = JSON.parse(resp.body) as Record<string, Object>;
    const token: string = jStr(json, 'captcha_token');
    if (token.length > 0) {
      // App 通道签名稳定，参照 Kotlin 视为进程内长期有效
      const cap: XunleiCaptcha = { token: token, expiresAtMs: Number.MAX_SAFE_INTEGER };
      return cap;
    }
    Logger.warn(TAG, `App 通道 captcha/init 失败 code=${resp.code} err=${jStr(json, 'error')}`);
  } catch (e) {
    Logger.warn(TAG, `App 通道 captcha/init 异常 ${JSON.stringify(e)}`);
  }
  return undefined;
}

/** 网页 token 刷新（对应 Kotlin refreshToken 的 web 分支：JSON + 桌面 UA + 无 client_secret） */
async function refreshWebToken(credential: string, cred: XunleiCredential, deviceId: string): Promise<boolean> {
  let rt: string = gAccessCredKey === credential && gRefreshCache.length > 0 ? gRefreshCache : cred.refreshToken;
  if (rt.length === 0) {
    return false;
  }
  try {
    const body: Record<string, Object> = {
      'grant_type': 'refresh_token',
      'client_id': WEB_CLIENT_ID,
      'refresh_token': rt,
    };
    const headers: Record<string, string> = {
      'Content-Type': 'application/json',
      'X-Device-Id': deviceId,
      'X-Client-Id': WEB_CLIENT_ID,
      'Origin': 'https://pan.xunlei.com',
      'Referer': 'https://pan.xunlei.com/',
      'User-Agent': DESKTOP_UA,
      // 桌面 UA 必须同步这套 client hints：只改 UA 不同步 Sec-CH-UA 会被判成移动端而冲突
      'Sec-Ch-Ua': DESKTOP_SEC_CH_UA,
      'Sec-Ch-Ua-Mobile': DESKTOP_SEC_CH_UA_MOBILE,
      'Sec-Ch-Ua-Platform': DESKTOP_SEC_CH_UA_PLATFORM,
    };
    const resp: CloudHttpResult = await CloudHttp.request('POST', TOKEN_URL, headers, JSON.stringify(body));
    const json: Record<string, Object> = JSON.parse(resp.body) as Record<string, Object>;
    const at: string = jStr(json, 'access_token') || jStr(json, 'accessToken');
    if (at.length === 0) {
      Logger.warn(TAG, `token 刷新失败 code=${resp.code} err=${jStr(json, 'error')}`);
      return false;
    }
    gAccessCredKey = credential;
    gAccessCache = at;
    gRefreshCache = jStr(json, 'refresh_token') || jStr(json, 'refreshToken') || rt;
    return true;
  } catch (e) {
    Logger.warn(TAG, `token 刷新异常 ${JSON.stringify(e)}`);
    return false;
  }
}

/** 取有效 access_token：缓存 → 凭证 access_token → refresh_token 换新 */
async function resolveAccessToken(credential: string, cred: XunleiCredential, deviceId: string): Promise<string> {
  if (gAccessCredKey === credential && gAccessCache.length > 0) {
    return gAccessCache;
  }
  if (cred.accessToken.length > 0) {
    return cred.accessToken;
  }
  if (cred.refreshToken.length === 0) {
    return '';
  }
  const ok: boolean = await refreshWebToken(credential, cred, deviceId);
  return ok ? gAccessCache : '';
}

/** 取有效 captcha_token：缓存（带过期）→ 网页通道 → App 通道 → 凭证自带兜底 */
async function obtainCaptcha(credential: string, cred: XunleiCredential,
  deviceId: string, action: string): Promise<string> {
  if (gCaptchaCredKey === credential && gCaptchaToken.length > 0 && gCaptchaExpire > Date.now()) {
    return gCaptchaToken;
  }
  let cap: XunleiCaptcha | undefined = await initWebCaptcha(deviceId, action, cred.userId);
  if (cap === undefined) {
    cap = await initAppCaptcha(deviceId, action, cred.userId);
  }
  if (cap !== undefined && cap.token.length > 0) {
    gCaptchaCredKey = credential;
    gCaptchaToken = cap.token;
    gCaptchaExpire = cap.expiresAtMs;
    return cap.token;
  }
  // 兜底：localStorage 里页面自己刷新的 token（可能已过期，过期会被服务端拒后重取）
  return cred.captchaToken;
}

/**
 * pan 调用（对应 Kotlin panCall/panCallInternal）：
 * Bearer + 设备 + captcha 头；401 用 refresh_token 换新重试一次，
 * captcha_invalid 重取 captcha 重试一次；成功返回 data（无 data 包裹时返回顶层）。
 */
async function panCall(credential: string, action: string, url: string): Promise<Record<string, Object>> {
  const cred: XunleiCredential = parseCredential(credential);
  const deviceId: string = cred.deviceId.length > 0 ? cred.deviceId : ensureDeviceId();
  let access: string = await resolveAccessToken(credential, cred, deviceId);
  if (access.length === 0) {
    throw new Error('未读取到有效凭证（access_token），请重新登录迅雷网页版');
  }
  for (let attempt: number = 0; attempt < 2; attempt++) {
    const captchaToken: string = await obtainCaptcha(credential, cred, deviceId, action);
    const headers: Record<string, string> = {
      'User-Agent': WEB_UA,
      'X-Device-Id': deviceId,
      'X-Client-Version': APP_CLIENT_VERSION,
      'Content-Type': 'application/json',
      'Origin': 'https://pan.xunlei.com',
      'Referer': 'https://pan.xunlei.com/',
      'Authorization': `Bearer ${access}`,
    };
    if (captchaToken.length > 0) {
      headers['X-Captcha-Token'] = captchaToken;
    }
    const resp: CloudHttpResult = await CloudHttp.request('GET', url, headers);
    if (resp.body.length === 0) {
      throw new Error('请求失败：响应为空');
    }
    let json: Record<string, Object>;
    try {
      json = JSON.parse(resp.body) as Record<string, Object>;
    } catch (e) {
      throw new Error(`响应解析失败（HTTP ${resp.code}）`);
    }
    const failed: boolean = resp.code < 200 || resp.code >= 400 || json['error'] !== undefined;
    if (!failed) {
      const data: Record<string, Object> | undefined = jObj(json['data']);
      return data !== undefined ? data : json;
    }
    const err: string = jStr(json, 'error');
    // access_token 过期（401/unauthenticated）：refresh_token 换新 → 重试（对齐官方抓包）
    if ((resp.code === 401 || err === 'unauthenticated') && attempt === 0 && cred.refreshToken.length > 0) {
      if (await refreshWebToken(credential, cred, deviceId)) {
        access = gAccessCache;
        // 换 token 后旧 captcha 作废，下一轮重新初始化
        gCaptchaToken = '';
        gCaptchaExpire = 0;
        continue;
      }
    }
    if (err === 'captcha_invalid' && attempt === 0) {
      // client_id 配错：回退谁都救不回来（网页会话同样只认网页 client_id），直接报错
      if (resp.body.includes('client_id not match')) {
        throw new Error('验证码与当前登录方式不匹配，请重新登录迅雷网页版');
      }
      const web: XunleiCaptcha | undefined = await initWebCaptcha(deviceId, action, cred.userId);
      const cap: XunleiCaptcha | undefined = web !== undefined ? web
        : await initAppCaptcha(deviceId, action, cred.userId);
      if (cap !== undefined && cap.token.length > 0) {
        gCaptchaCredKey = credential;
        gCaptchaToken = cap.token;
        gCaptchaExpire = cap.expiresAtMs;
        continue;
      }
    }
    const msg: string = jStr(json, 'error_description') || jStr(json, 'message') || err || '请求失败';
    throw new Error(msg);
  }
  throw new Error('验证码刷新后仍失败');
}

/** 迅雷网盘客户端（对应 Kotlin XunleiApi 的浏览/取直链子集） */
export function makeXunleiProvider(): CloudProviderClient {
  const client: CloudProviderClient = {
    kind: CloudKind.XUNLEI,
    title: CloudKind.title(CloudKind.XUNLEI),

    validate: async (credential: string): Promise<string> => {
      if (credential.trim().length === 0) {
        throw new Error('未读取到登录凭证');
      }
      // 真打一次云盘接口判断登录态（对应 Kotlin verifyAccessToken，走 GET /drive/v1/about）
      const json: Record<string, Object> =
        await panCall(credential, 'GET:/drive/v1/about', `${PAN_BASE}/drive/v1/about`);
      // 通道差异：App 通道包 data（panCall 已剥），网页通道顶层 kind/quota；两种结构都接受
      const ok: boolean = jObj(json['quota']) !== undefined || jStr(json, 'kind') === 'drive#about';
      if (!ok) {
        throw new Error('登录态校验失败，请重新登录迅雷网页版');
      }
      const cred: XunleiCredential = parseCredential(credential);
      return cred.nickname.length > 0 ? cred.nickname : '迅雷网盘用户';
    },

    // 迅雷根目录 parent_id 为空串
    rootId: (): string => '',

    listDir: async (credential: string, dirId: string): Promise<CloudFile[]> => {
      const all: CloudFile[] = [];
      let pageToken: string = '';
      for (let page: number = 0; page < 100; page++) {
        const filters: string = encodeURIComponent('{"trashed":{"eq":false}}');
        const url: string = `${FILES_URL}?parent_id=${dirId}` +
          `&page_token=${encodeURIComponent(pageToken)}&limit=100&with_audit=true&filters=${filters}` +
          `&thumbnail_size=SIZE_SMALL`;
        const data: Record<string, Object> = await panCall(credential, 'GET:/drive/v1/files', url);
        const files: Array<Object> = jArr(data['files']);
        for (const item of files) {
          const it: Record<string, Object> | undefined = jObj(item);
          if (!it) {
            continue;
          }
          const file: CloudFile = {
            fid: jStr(it, 'id'),
            name: jStr(it, 'name'),
            size: jNum(it, 'size'),
            isDir: jStr(it, 'kind') === 'drive#folder',
            pickToken: '',
            modifyTime: jStr(it, 'modified_time'),
          };
          if (file.fid.length > 0) {
            all.push(file);
          }
        }
        // next_page_token 为空串表示已到末页
        const next: string = jStr(data, 'next_page_token');
        if (next.length === 0) {
          break;
        }
        pageToken = next;
      }
      return all;
    },

    getDownloadLink: async (credential: string, file: CloudFile): Promise<CloudDownloadLink> => {
      const url: string = `${FILES_URL}/${file.fid}?_magic=2021&usage=PLAY&thumbnail_size=SIZE_LARGE` +
        `&with=hdr10&with=subtitle_files&with=task&with=public_share_tag`;
      const data: Record<string, Object> =
        await panCall(credential, `GET:/drive/v1/files/${file.fid}`, url);
      const links: Record<string, Object> | undefined = jObj(data['links']);
      const octet: Record<string, Object> | undefined =
        links !== undefined ? jObj(links['application/octet-stream']) : undefined;
      const link: string = octet !== undefined ? jStr(octet, 'url') : '';
      const finalUrl: string = link.length > 0 ? link : jStr(data, 'web_content_link');
      if (finalUrl.length === 0) {
        throw new Error('取直链失败：响应缺少下载链接');
      }
      // 签名 URL 无需 Cookie；UA 必须用官方 App UA（浏览器 UA 会被 CDN 降级，对齐 Kotlin 下载头）
      const dlHeaders: Record<string, string> = { 'User-Agent': APP_UA };
      return {
        url: finalUrl,
        fileName: jStr(data, 'name') || file.name,
        size: jNum(data, 'size') || file.size,
        headers: dlHeaders,
      };
    },
  };
  return client;
}

/** 迅雷登录入口（网页登录页；登录态在 localStorage，需在页面内执行取数脚本，见 Kotlin READ_SCRIPT） */
export const XUNLEI_SPEC: ProviderSpec = {
  kind: CloudKind.XUNLEI,
  title: CloudKind.title(CloudKind.XUNLEI),
  loginUrl: 'https://pan.xunlei.com/',
  cookieDomain: 'https://pan.xunlei.com',
  credentialType: CredentialType.TOKEN,
  isPlausible: (c: string): boolean => {
    const cred: XunleiCredential = parseCredential(c);
    return isValidToken(cred.accessToken) || isValidToken(cred.refreshToken);
  },
};
