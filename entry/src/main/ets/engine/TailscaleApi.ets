import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';

interface TokenResponse {
  access_token?: string;
}

interface TokenOutcome {
  token: string;
  error: string;
}

/** Tailscale 管理 API：通过 OAuth client（devices:core）删除设备；区分鉴权、权限、未找到与网络错误。 */
export class TailscaleApi {
  private static async requestToken(clientId: string, clientSecret: string): Promise<TokenOutcome> {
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
        connectTimeout: 15000,
        readTimeout: 15000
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
      console.warn('[YMesh] tailscale api token failed: ' + (error as Error).message);
      return { token: '', error: 'network' };
    } finally {
      request.destroy();
    }
  }

  /**
   * 删除指定设备；返回结果码：ok / unauthorized / forbidden / not_found / network / failed。
   */
  static async deleteDevice(clientId: string, clientSecret: string, deviceId: string): Promise<string> {
    const outcome = await TailscaleApi.requestToken(clientId, clientSecret);
    if (outcome.token.length === 0) {
      return outcome.error.length > 0 ? outcome.error : 'failed';
    }
    const request = http.createHttp();
    try {
      const response = await request.request(
        'https://api.tailscale.com/api/v2/device/' + encodeURIComponent(deviceId), {
          method: http.RequestMethod.DELETE,
          header: {
            'Authorization': 'Bearer ' + outcome.token,
            'Accept': 'application/json'
          },
          expectDataType: http.HttpDataType.STRING,
          connectTimeout: 15000,
          readTimeout: 15000
        });
      const code = response.responseCode;
      if (code === 200 || code === 204) {
        return 'ok';
      }
      if (code === 401) {
        return 'unauthorized';
      }
      if (code === 403) {
        return 'forbidden';
      }
      if (code === 404) {
        return 'not_found';
      }
      return 'failed';
    } catch (error) {
      console.warn('[YMesh] tailscale api delete device failed: ' + (error as Error).message);
      return 'network';
    } finally {
      request.destroy();
    }
  }
}
