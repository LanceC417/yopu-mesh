/** 严格校验本次挂载的 TUN IPv4 地址：必须在 Tailscale 网段 100.64.0.0/10 内。 */
export function isValidTunAddress(address: string): boolean {
  if (address.length < 7 || address.length > 15) {
    return false;
  }
  const parts: string[] = address.split('.');
  if (parts.length !== 4) {
    return false;
  }
  const octets: number[] = [];
  for (let i = 0; i < 4; i++) {
    const part = parts[i];
    if (part.length === 0 || part.length > 3) {
      return false;
    }
    if (part.length > 1 && part.charCodeAt(0) === 48) {
      return false;
    }
    for (let j = 0; j < part.length; j++) {
      const code = part.charCodeAt(j);
      if (code < 48 || code > 57) {
        return false;
      }
    }
    const value = Number(part);
    if (!Number.isInteger(value) || value < 0 || value > 255) {
      return false;
    }
    octets.push(value);
  }
  if (octets[0] !== 100 || octets[1] < 64 || octets[1] > 127) {
    return false;
  }
  // 只拒绝整个 /10 的网段与广播边界；每个 /16 内部地址（如 x.y.z.255 / x.y.zw.0）仍属合法主机地址。
  if ((octets[0] === 100 && octets[1] === 64 && octets[2] === 0 && octets[3] === 0) ||
    (octets[0] === 100 && octets[1] === 127 && octets[2] === 255 && octets[3] === 255)) {
    return false;
  }
  return true;
}

/** 严格校验请求主机名：小写字母/数字/连字符，1..63，不以连字符开头或结尾。 */
export function isValidHostname(hostname: string): boolean {
  if (hostname.length < 1 || hostname.length > 63) {
    return false;
  }
  for (let i = 0; i < hostname.length; i++) {
    const code = hostname.charCodeAt(i);
    const lower = code >= 97 && code <= 122;
    const digit = code >= 48 && code <= 57;
    if (!lower && !digit && code !== 45) {
      return false;
    }
  }
  if (hostname.charCodeAt(0) === 45 || hostname.charCodeAt(hostname.length - 1) === 45) {
    return false;
  }
  return true;
}
