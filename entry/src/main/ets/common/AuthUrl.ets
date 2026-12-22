import { url } from '@kit.ArkTS';

/** 允许打开/展示的官方授权主机白名单（仅 Tailscale 官方登录页）。 */
const OFFICIAL_AUTH_HOSTS: string[] = ['login.tailscale.com'];

export interface ParsedAuthUrl {
  /** 规范化后的 HTTPS 链接（展示与打开使用同一结果）。 */
  url: string;
  /** 主机名（用于界面提示确认官方域名）。 */
  host: string;
}

/**
 * 严格解析授权链接：必须是 HTTPS、无控制字符/换行、主机属于官方白名单。
 * 返回 null 表示该链接既不能展示也不能打开。
 */
export function parseAuthUrl(raw: string): ParsedAuthUrl | null {
  const text = raw.trim();
  if (text.length === 0 || text.length > 4096) {
    return null;
  }
  if (text.indexOf('\n') >= 0 || text.indexOf('\r') >= 0 || text.indexOf(' ') >= 0) {
    return null;
  }
  try {
    const parsed = url.URL.parseURL(text);
    if (parsed.protocol !== 'https:') {
      return null;
    }
    const host = parsed.hostname.toLowerCase();
    let allowed = false;
    for (let i = 0; i < OFFICIAL_AUTH_HOSTS.length; i++) {
      if (host === OFFICIAL_AUTH_HOSTS[i]) {
        allowed = true;
        break;
      }
    }
    if (!allowed || parsed.port.length > 0 || parsed.username.length > 0 || parsed.password.length > 0) {
      return null;
    }
    return { url: parsed.href, host: host };
  } catch (error) {
    return null;
  }
}
