import { asset } from '@kit.AssetStoreKit';
import { util } from '@kit.ArkTS';

const API_SECRET_ALIAS = 'ymesh_api_client_secret';

function aliasBytes(): Uint8Array {
  return new util.TextEncoder().encodeInto(API_SECRET_ALIAS);
}

/** 把 Tailscale API Client Secret 存入系统资产库（加密存储），不落明文偏好。 */
export async function saveApiSecret(secret: string): Promise<boolean> {
  try {
    const map: asset.AssetMap = new Map();
    map.set(asset.Tag.ALIAS, aliasBytes());
    map.set(asset.Tag.SECRET, new util.TextEncoder().encodeInto(secret));
    map.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
    map.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE);
    await asset.add(map);
    return true;
  } catch (error) {
    console.warn('[YMesh] save api secret failed: ' + (error as Error).message);
    return false;
  }
}

export async function loadApiSecret(): Promise<string> {
  try {
    const query: asset.AssetMap = new Map();
    query.set(asset.Tag.ALIAS, aliasBytes());
    query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
    const result = await asset.query(query);
    if (result.length > 0) {
      const value = result[0].get(asset.Tag.SECRET);
      if (value instanceof Uint8Array) {
        return util.TextDecoder.create('utf-8').decodeToString(value);
      }
    }
  } catch (error) {
    // 资产不存在或不可用时视为未保存。
  }
  return '';
}

export async function removeApiSecret(): Promise<void> {
  try {
    const query: asset.AssetMap = new Map();
    query.set(asset.Tag.ALIAS, aliasBytes());
    await asset.remove(query);
  } catch (error) {
    // 忽略不存在等错误。
  }
}
