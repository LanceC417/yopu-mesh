import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';

interface TokenResponse {
  access_token?: string;
}

export interface TokenOutcome {
  /** 空串表示成功，否则为 unauthorized / forbidden / network / timeout / failed。 */
  error: string;
  token: string;
}

export interface DeleteOutcome {
  /** ok / unauthorized / forbidden / not_found / network / timeout / failed。 */
  code: string;
}

export interface QueryOutcome {
  /** exists / not_found / unauthorized / forbidden / network / timeout / failed。 */
  code: string;
  /** online 表示阻止删除，recheck 还需刷新对端，unknown 表示证据不足。 */
  status: string;
  /** 响应明确标记为当前本机节点时为 true。 */
  isSelf: boolean;
  /** 响应中返回的设备标识（如有）。 */
  id: string;
  name?: string;
}

interface DeviceResponse {
  name?: string;
  id?: string;
  nodeId?: string;
  connectedToControl?: boolean;
  lastSeen?: string;
  online?: boolean;
  status?: string;
  isSelf?: boolean;
}

const REQUEST_TIMEOUT_MS: number = 15000;
const WRAPPER_TIMEOUT_MS: number = 18000;

function withTimeout<T>(task: Promise<T>, rejectValue: T): Promise<T> {
  return new Promise<T>((resolve: (value: T) => void) => {
    let settled = false;
    const timer = setTimeout(() => {
      if (!settled) {
        settled = true;
        resolve(rejectValue);
      }
    }, WRAPPER_TIMEOUT_MS);
    task.then((value: T) => {
      if (!settled) {
        settled = true;
        clearTimeout(timer);
        resolve(value);
      }
    }).catch(() => {
      if (!settled) {
        settled = true;
        clearTimeout(timer);
        resolve(rejectValue);
      }
    });
  });
}

/**
 * Tailscale 管理 API：OAuth client（devices:core）取访问令牌、删除设备与查询设备结果。
 * 删除超时后由调用方先查询结果，禁止盲目重复 DELETE。
 */
/** MagicDNS 的机器名为 DNS 单标签，不接受空值（空值会重置服务器名称）。 */
export function isValidMachineName(name: string): boolean {
  return /^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$/.test(name);
}

export class TailscaleApi {
  /** 申请访问令牌；仅返回错误码，不记录凭据或令牌。 */
  static async requestAccessToken(clientId: string, clientSecret: string): Promise<TokenOutcome> {
    const request = http.createHttp();
    try {
      const encoder = new util.TextEncoder();
      const encoded = encoder.encodeInto(clientId + ':' + clientSecret);
      const basic = new util.Base64Helper().encodeToStringSync(encoded);
      const response = await request.request('https://api.tailscale.com/api/v2/oauth/token', {
        method: http.RequestMethod.POST,
        header: {
          'Content-Type': 'application/x-www-form-urlencoded',
          'Authorization': 'Basic ' + basic
        },
        extraData: 'grant_type=client_credentials&scope=devices%3Acore',
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: REQUEST_TIMEOUT_MS,
        readTimeout: REQUEST_TIMEOUT_MS
      });
      const code = response.responseCode;
      if (code === 400 || code === 401) {
        return { token: '', error: 'unauthorized' };
      }
      if (code === 403) {
        return { token: '', error: 'forbidden' };
      }
      if (code !== 200) {
        return { token: '', error: 'failed' };
      }
      const parsed = JSON.parse(String(response.result)) as TokenResponse;
      const token = parsed.access_token !== undefined ? parsed.access_token : '';
      return { token: token, error: token.length > 0 ? '' : 'failed' };
    } catch (error) {
      const err = error as BusinessError;
      const message = err.message !== undefined ? err.message.toLowerCase() : '';
      console.warn('[YMesh] tailscale api token failed code=' + err.code);
      if (message.indexOf('timeout') >= 0) {
        return { token: '', error: 'timeout' };
      }
      return { token: '', error: 'network' };
    } finally {
      request.destroy();
    }
  }

  /** 执行一次 DELETE（不重试）。超时返回 timeout，由调用方查询结果。 */
  static async deleteDeviceOnce(token: string, deviceId: string): Promise<DeleteOutcome> {
    const request = http.createHttp();
    const unknown: DeleteOutcome = { code: 'timeout' };
    try {
      const run: Promise<DeleteOutcome> = (async (): Promise<DeleteOutcome> => {
        try {
          const response = await request.request(
            'https://api.tailscale.com/api/v2/device/' + encodeURIComponent(deviceId), {
              method: http.RequestMethod.DELETE,
              header: {
                'Authorization': 'Bearer ' + token,
                'Accept': 'application/json'
              },
              expectDataType: http.HttpDataType.STRING,
              connectTimeout: REQUEST_TIMEOUT_MS,
              readTimeout: REQUEST_TIMEOUT_MS
            });
          const code = response.responseCode;
          if (code === 200 || code === 204) {
            return { code: 'ok' };
          }
          if (code === 401) {
            return { code: 'unauthorized' };
          }
          if (code === 403) {
            return { code: 'forbidden' };
          }
          if (code === 404) {
            return { code: 'not_found' };
          }
          return { code: 'failed' };
        } catch (error) {
          const err = error as BusinessError;
          const message = err.message !== undefined ? err.message.toLowerCase() : '';
          console.warn('[YMesh] tailscale api delete failed code=' + err.code);
          if (message.indexOf('timeout') >= 0) {
            return { code: 'timeout' };
          }
          return { code: 'network' };
        }
      })();
      return await withTimeout<DeleteOutcome>(run, unknown);
    } finally {
      request.destroy();
    }
  }

  /** 修改真实 Tailscale 机器名；使用与删除相同的 devices:core 权限，不重试写请求。 */
  static async renameDeviceOnce(token: string, deviceId: string, name: string): Promise<DeleteOutcome> {
    const request = http.createHttp();
    try {
      const run: Promise<DeleteOutcome> = (async (): Promise<DeleteOutcome> => {
        try {
          const response = await request.request(
            'https://api.tailscale.com/api/v2/device/' + encodeURIComponent(deviceId) + '/name', {
              method: http.RequestMethod.POST,
              header: {
                'Authorization': 'Bearer ' + token,
                'Content-Type': 'application/json',
                'Accept': 'application/json'
              },
              extraData: JSON.stringify({ name: name }),
              expectDataType: http.HttpDataType.STRING,
              connectTimeout: REQUEST_TIMEOUT_MS,
              readTimeout: REQUEST_TIMEOUT_MS
            });
          const code = response.responseCode;
          if (code === 200 || code === 204) {
            return { code: 'ok' };
          }
          if (code === 400 || code === 409 || code === 422) {
            return { code: 'invalid_name' };
          }
          if (code === 401) {
            return { code: 'unauthorized' };
          }
          if (code === 403) {
            return { code: 'forbidden' };
          }
          if (code === 404) {
            return { code: 'not_found' };
          }
          return { code: 'failed' };
        } catch (error) {
          const err = error as BusinessError;
          console.warn('[YMesh] tailscale api rename failed code=' + err.code);
          return { code: 'network' };
        }
      })();
      return await withTimeout<DeleteOutcome>(run, { code: 'timeout' });
    } finally {
      request.destroy();
    }
  }

  /** 查询设备当前状态（用于删除前最终权威复核及删除超时后确认结果）。 */
  static async queryDevice(token: string, deviceId: string): Promise<QueryOutcome> {
    const request = http.createHttp();
    const unknown: QueryOutcome = { code: 'timeout', status: 'unknown', isSelf: false, id: '' };
    try {
      const run: Promise<QueryOutcome> = (async (): Promise<QueryOutcome> => {
        try {
          const response = await request.request(
            'https://api.tailscale.com/api/v2/device/' + encodeURIComponent(deviceId), {
              method: http.RequestMethod.GET,
              header: {
                'Authorization': 'Bearer ' + token,
                'Accept': 'application/json'
              },
              expectDataType: http.HttpDataType.STRING,
              connectTimeout: REQUEST_TIMEOUT_MS,
              readTimeout: REQUEST_TIMEOUT_MS
            });
          const code = response.responseCode;
          if (code === 200) {
            let status = 'unknown';
            let isSelf = false;
            let id = '';
            let name = '';
            try {
              const parsed = JSON.parse(String(response.result)) as DeviceResponse;
              // v2 的 nodeId 对应本机 stable_id。旧版数字 id 不覆盖它。
              const primary = parsed.nodeId !== undefined ? parsed.nodeId : parsed.id;
              id = typeof primary === 'string' ? primary : '';
              isSelf = parsed.isSelf === true;
              name = typeof parsed.name === 'string' ? parsed.name : '';
              if (parsed.connectedToControl === true || parsed.online === true || parsed.status === 'online') {
                status = 'online';
              } else if (parsed.connectedToControl === false && typeof parsed.lastSeen === 'string' &&
                Date.parse(parsed.lastSeen) > 0 && Date.parse(parsed.lastSeen) <= Date.now() &&
                (parsed.status === undefined || parsed.status === 'offline') &&
                (parsed.online === undefined || parsed.online === false) &&
                (parsed.isSelf === undefined || parsed.isSelf === false)) {
                // 未连接控制服务器不能单独证明离线，需另取本次对端同步证据。
                status = 'recheck';
              }
            } catch (parseError) {
              status = 'unknown';
            }
            return { code: 'exists', status: status, isSelf: isSelf, id: id, name: name };
          }
          if (code === 404) {
            return { code: 'not_found', status: 'unknown', isSelf: false, id: '' };
          }
          if (code === 401) {
            return { code: 'unauthorized', status: 'unknown', isSelf: false, id: '' };
          }
          if (code === 403) {
            return { code: 'forbidden', status: 'unknown', isSelf: false, id: '' };
          }
          return { code: 'failed', status: 'unknown', isSelf: false, id: '' };
        } catch (error) {
          const err = error as BusinessError;
          const message = err.message !== undefined ? err.message.toLowerCase() : '';
          console.warn('[YMesh] tailscale api query failed code=' + err.code);
          if (message.indexOf('timeout') >= 0) {
            return { code: 'timeout', status: 'unknown', isSelf: false, id: '' };
          }
          return { code: 'network', status: 'unknown', isSelf: false, id: '' };
        }
      })();
      return await withTimeout<QueryOutcome>(run, unknown);
    } finally {
      request.destroy();
    }
  }
}
