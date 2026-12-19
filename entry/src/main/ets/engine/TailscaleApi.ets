import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';

interface TokenResponse {
  access_token?: string;
}

/** Tailscale 管理 API：通过 OAuth client（devices:core）删除设备。 */
export class TailscaleApi {
  private static async requestToken(clientId: string, clientSecret: string): Promise<string> {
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
      if (response.responseCode !== 200) {
        return '';
      }
      const parsed = JSON.parse(String(response.result)) as TokenResponse;
      return parsed.access_token !== undefined ? parsed.access_token : '';
    } catch (error) {
      console.warn('[YMesh] tailscale api token failed: ' + (error as Error).message);
      return '';
    } finally {
      request.destroy();
    }
  }

  /** 删除指定设备；返回 true 表示服务端已删除。 */
  static async deleteDevice(clientId: string, clientSecret: string, deviceId: string): Promise<boolean> {
    const token = await TailscaleApi.requestToken(clientId, clientSecret);
    if (token.length === 0) {
      return false;
    }
    const request = http.createHttp();
    try {
      const response = await request.request(
        'https://api.tailscale.com/api/v2/device/' + encodeURIComponent(deviceId), {
          method: http.RequestMethod.DELETE,
          header: {
            'Authorization': 'Bearer ' + token,
            'Accept': 'application/json'
          },
          expectDataType: http.HttpDataType.STRING,
          connectTimeout: 15000,
          readTimeout: 15000
        });
      return response.responseCode === 200 || response.responseCode === 204;
    } catch (error) {
      console.warn('[YMesh] tailscale api delete device failed: ' + (error as Error).message);
      return false;
    } finally {
      request.destroy();
    }
  }
}
