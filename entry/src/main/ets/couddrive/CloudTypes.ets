/**
 * 云盘公共类型（对应 Kotlin ShareModels / CloudModels）。
 * CloudKind 的值与 model/DownloadTask 的 Platform 常量一致，
 * 保证「网盘 → 下载任务 → 平台线程数设置」三处用同一套标识。
 */

/** 网盘类型标识（string 常量，便于作为 DB/设置键） */
export class CloudKind {
  static readonly QUARK: string = 'quark';
  static readonly UC: string = 'uc';
  static readonly BAIDU: string = 'baidu';
  static readonly PAN115: string = 'pan115';
  static readonly PAN123: string = 'pan123';
  static readonly XUNLEI: string = 'xunlei';
  static readonly C139: string = 'c139';
  static readonly GUANGYA: string = 'guangya';
  static readonly LANZOU: string = 'lanzou';
  static readonly ILANZOU: string = 'ilanzou';

  /** 展示名（未收录返回原标识） */
  static title(kind: string): string {
    switch (kind) {
      case CloudKind.QUARK:
        return '夸克网盘';
      case CloudKind.UC:
        return 'UC网盘';
      case CloudKind.BAIDU:
        return '百度网盘';
      case CloudKind.PAN115:
        return '115网盘';
      case CloudKind.PAN123:
        return '123云盘';
      case CloudKind.XUNLEI:
        return '迅雷网盘';
      case CloudKind.C139:
        return '天翼云盘(139邮箱)';
      case CloudKind.GUANGYA:
        return '光鸭云盘';
      case CloudKind.LANZOU:
        return '蓝奏云';
      case CloudKind.ILANZOU:
        return '蓝奏云优享版';
      default:
        return kind;
    }
  }

  /** 下载平台标识（用于线程数设置键 download_threads_{platform}） */
  static platformOf(kind: string): string {
    return kind;
  }
}

/** 凭证形态：Cookie（多数平台）或 Bearer Token（123 云盘） */
export class CredentialType {
  static readonly COOKIE: string = 'cookie';
  static readonly TOKEN: string = 'token';
}

/** 网盘文件条目 */
export interface CloudFile {
  /** 文件/目录 ID（百度为 fs_id，115 目录为 cid） */
  fid: string;
  name: string;
  /** 字节数（目录为 0） */
  size: number;
  isDir: boolean;
  /** 取直链辅助字段（115 pickcode / 123 etag|s3keyFlag|fileId / 百度 path），非文件不保证有值 */
  pickToken: string;
  /** 修改时间（各平台原始字符串：秒级时间戳或 ISO） */
  modifyTime: string;
}

/** 下载直链结果 */
export interface CloudDownloadLink {
  url: string;
  fileName: string;
  size: number;
  /** 下载该直链所需请求头（Cookie/UA/Referer） */
  headers: Record<string, string>;
}

/** 登录入口描述（WebLoginPage 按此驱动网页登录） */
export interface ProviderSpec {
  kind: string;
  title: string;
  /** 网页 PC 登录页地址 */
  loginUrl: string;
  /** 取 Cookie 的域（WebCookieManager.fetchCookieSync 参数） */
  cookieDomain: string;
  /** 凭证形态：cookie / token */
  credentialType: string;
  /** 凭证形态初筛（如 Cookie 必须含 __puus=）；通过后才做真实网络校验 */
  isPlausible: (credential: string) => boolean;
}

/** 已登录的网盘账户 */
export interface CloudAccount {
  /** 账户唯一 id（kind + 时间戳；类型为字符串便于存储） */
  id: string;
  kind: string;
  nickname: string;
  /** Cookie 或 Bearer Token */
  credential: string;
  createTime: number;
  lastValidTime: number;
}
