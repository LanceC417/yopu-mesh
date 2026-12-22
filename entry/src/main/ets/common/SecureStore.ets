import { asset } from '@kit.AssetStoreKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';

const API_SECRET_ALIAS = 'ymesh_api_client_secret';
const ASSET_NOT_FOUND: number = 24000002;

function aliasBytes(): Uint8Array {
  return new util.TextEncoder().encodeInto(API_SECRET_ALIAS);
}

export interface SecretLoadResult {
  /** ok / not_found / error */
  status: string;
  secret: string;
}

async function restoreApiSecret(previous: SecretLoadResult): Promise<boolean> {
  if (previous.status === 'ok') {
    try {
      const map: asset.AssetMap = new Map();
      map.set(asset.Tag.ALIAS, aliasBytes());
      map.set(asset.Tag.SECRET, new util.TextEncoder().encodeInto(previous.secret));
      map.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
      map.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE);
      await asset.add(map);
    } catch (error) {
      const code = (error as BusinessError).code;
      console.warn('[YMesh] restore api secret failed code=' + code);
      return false;
    }
    const verified = await loadApiSecret();
    return verified.status === 'ok' && verified.secret === previous.secret;
  }
  if (previous.status === 'not_found') {
    return await removeApiSecret();
  }
  return false;
}

/** 把 Tailscale API Client Secret 存入系统资产库（加密存储），写入后读回核验；绝不写明文偏好或日志。 */
export async function saveApiSecret(secret: string): Promise<boolean> {
  if (secret.length === 0) {
    return false;
  }
  // 旧值无法读取（例如资产库暂不可用）时禁止覆盖：区分「明确不存在」与「读取失败」。
  const current = await loadApiSecret();
  if (current.status === 'error') {
    return false;
  }
  try {
    // 使用 OVERWRITE 一次性写入/替换，失败时保留原有已验证凭据，不先删除旧值。
    const map: asset.AssetMap = new Map();
    map.set(asset.Tag.ALIAS, aliasBytes());
    map.set(asset.Tag.SECRET, new util.TextEncoder().encodeInto(secret));
    map.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
    map.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE);
    await asset.add(map);
    const verified = await loadApiSecret();
    if (verified.status !== 'ok' || verified.secret !== secret) {
      console.warn('[YMesh] api secret verification failed status=' + verified.status);
      // 写后校验失败视为本次写入未生效：尽力恢复原值并核实，避免旧资产被未确认的新值覆盖。
      await restoreApiSecret(current);
      return false;
    }
    return true;
  } catch (error) {
    const code = (error as BusinessError).code;
    console.warn('[YMesh] save api secret failed code=' + code);
    return false;
  }
}

/** 读取 API Client Secret：区分不存在与读取失败，调用方据此决定是否允许自动启用。 */
export async function loadApiSecret(): Promise<SecretLoadResult> {
  try {
    const query: asset.AssetMap = new Map();
    query.set(asset.Tag.ALIAS, aliasBytes());
    query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
    const result = await asset.query(query);
    if (result.length > 0) {
      const value = result[0].get(asset.Tag.SECRET);
      if (value instanceof Uint8Array) {
        return { status: 'ok', secret: util.TextDecoder.create('utf-8').decodeToString(value) };
      }
      return { status: 'error', secret: '' };
    }
    return { status: 'not_found', secret: '' };
  } catch (error) {
    const code = (error as BusinessError).code;
    if (code === ASSET_NOT_FOUND) {
      return { status: 'not_found', secret: '' };
    }
    console.warn('[YMesh] load api secret failed code=' + code);
    return { status: 'error', secret: '' };
  }
}

/** 删除 API Client Secret 并核实已不存在；不存在视为幂等成功，删除失败返回 false。 */
export async function removeApiSecret(): Promise<boolean> {
  try {
    const query: asset.AssetMap = new Map();
    query.set(asset.Tag.ALIAS, aliasBytes());
    await asset.remove(query);
  } catch (error) {
    const code = (error as BusinessError).code;
    if (code !== ASSET_NOT_FOUND) {
      console.warn('[YMesh] remove api secret failed code=' + code);
      return false;
    }
  }
  const verified = await loadApiSecret();
  return verified.status === 'not_found';
}
