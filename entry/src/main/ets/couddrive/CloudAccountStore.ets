import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { CloudAccount } from './CloudTypes';
import { Logger } from '../common/Logger';

/**
 * 网盘账户库（对应 Kotlin CloudAccountStore / AccountDao）。
 * 用 Preferences 存 JSON 数组：账户数量少（个位数），无需独立表；
 * 凭证仅保存在应用沙箱内，不落任何日志。
 */
export class CloudAccountStore {
  private static readonly TAG: string = 'AccountStore';
  private static readonly STORE: string = 'yunx_cloud_accounts';
  private static readonly KEY: string = 'accounts_json';

  private pref: preferences.Preferences | undefined = undefined;

  async init(context: common.Context): Promise<void> {
    if (this.pref) {
      return;
    }
    this.pref = await preferences.getPreferences(context, CloudAccountStore.STORE);
    Logger.debug(CloudAccountStore.TAG, '账户库就绪');
  }

  private async load(): Promise<CloudAccount[]> {
    if (!this.pref) {
      return [];
    }
    const raw: preferences.ValueType = await this.pref.get(CloudAccountStore.KEY, '[]');
    try {
      const parsed: Object = JSON.parse(String(raw)) as Object;
      if (!(parsed instanceof Array)) {
        return [];
      }
      const arr: Object[] = parsed as Object[];
      const list: CloudAccount[] = [];
      for (let i: number = 0; i < arr.length; i++) {
        const o: Record<string, Object> = arr[i] as Record<string, Object>;
        const account: CloudAccount = {
          id: String(o['id'] ?? ''),
          kind: String(o['kind'] ?? ''),
          nickname: String(o['nickname'] ?? ''),
          credential: String(o['credential'] ?? ''),
          createTime: Number(o['createTime'] ?? 0),
          lastValidTime: Number(o['lastValidTime'] ?? 0),
        };
        if (account.id.length > 0 && account.kind.length > 0) {
          list.push(account);
        }
      }
      return list;
    } catch (e) {
      Logger.warn(CloudAccountStore.TAG, `账户数据解析失败 ${JSON.stringify(e)}`);
      return [];
    }
  }

  private async save(list: CloudAccount[]): Promise<void> {
    if (!this.pref) {
      return;
    }
    await this.pref.put(CloudAccountStore.KEY, JSON.stringify(list));
    await this.pref.flush();
  }

  /** 新增或更新账户（同 kind + 同凭证视为同一账户：刷新昵称与校验时间） */
  async insert(account: CloudAccount): Promise<void> {
    const list: CloudAccount[] = await this.load();
    let id: string = account.id;
    if (id.length === 0) {
      id = `${account.kind}-${Date.now()}`;
    }
    const now: number = Date.now();
    const normalized: CloudAccount = {
      id: id,
      kind: account.kind,
      nickname: account.nickname,
      credential: account.credential,
      createTime: account.createTime > 0 ? account.createTime : now,
      lastValidTime: account.lastValidTime > 0 ? account.lastValidTime : now,
    };
    // 同 kind 已有同凭证账户：更新而非重复插入
    let replaced: boolean = false;
    for (let i: number = 0; i < list.length; i++) {
      const existing: CloudAccount = list[i];
      if (existing.kind === normalized.kind && existing.credential === normalized.credential) {
        list[i] = normalized;
        replaced = true;
        break;
      }
    }
    if (!replaced) {
      list.unshift(normalized);
    }
    await this.save(list);
    Logger.info(CloudAccountStore.TAG, `账户已保存 kind=${normalized.kind} nickname=${normalized.nickname}`);
  }

  async list(): Promise<CloudAccount[]> {
    return this.load();
  }

  async remove(id: string): Promise<void> {
    const list: CloudAccount[] = await this.load();
    const rest: CloudAccount[] = list.filter((a: CloudAccount): boolean => a.id !== id);
    await this.save(rest);
  }
}
