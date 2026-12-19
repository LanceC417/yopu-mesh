import { DeviceKind, MeshAccount, MeshDevice } from './MeshTypes';

/** 预览数据与官网概念预览一致，仅用于在真实引擎接入前验收界面与状态流转。 */
export const PREVIEW_AUTH_URL: string = 'https://login.tailscale.com/a/ymesh-preview';
export const PREVIEW_TAILNET: string = 'tailnet-demo.ts.net';

function isEn(): boolean {
  return AppStorage.get<string>('appLangCode') === 'en';
}

export function previewDevices(): MeshDevice[] {
  const en = isEn();
  const now = en ? 'Now' : '现在';
  const twoHours = en ? '2 hours ago' : '2 小时前';
  const yesterday = en ? 'Yesterday 18:40' : '昨天 18:40';
  return [
    {
      id: 'nas',
      name: en ? 'Home NAS' : '家的 NAS',
      platform: en ? 'Storage · Linux' : '存储 · Linux',
      kind: DeviceKind.Nas,
      ip: '100.105.133.113',
      dnsName: 'nas.tailnet-demo.ts.net',
      online: true,
      latencyMs: 12,
      lastSeen: now,
      keyExpiry: '2027-03-18'
    },
    {
      id: 'phone',
      name: en ? "Chen's Mate 70" : 'Chen 的 Mate 70',
      platform: en ? 'Phone · HarmonyOS' : '手机 · HarmonyOS',
      kind: DeviceKind.Phone,
      ip: '100.64.0.12',
      dnsName: 'mate-70.tailnet-demo.ts.net',
      online: true,
      latencyMs: 28,
      lastSeen: now,
      keyExpiry: '2027-01-22'
    },
    {
      id: 'tablet',
      name: 'MatePad Pro',
      platform: en ? 'Tablet · HarmonyOS' : '平板 · HarmonyOS',
      kind: DeviceKind.Tablet,
      ip: '100.64.0.18',
      dnsName: 'matepad-pro.tailnet-demo.ts.net',
      online: true,
      latencyMs: 34,
      lastSeen: now,
      keyExpiry: '2027-04-09'
    },
    {
      id: 'mac',
      name: en ? 'Study Mac' : '书房的 Mac',
      platform: en ? 'Computer · macOS' : '电脑 · macOS',
      kind: DeviceKind.Computer,
      ip: '100.88.14.6',
      dnsName: 'mac.tailnet-demo.ts.net',
      online: true,
      latencyMs: 8,
      lastSeen: now,
      keyExpiry: '2027-02-15'
    },
    {
      id: 'spare',
      name: en ? 'Spare phone' : '备用机',
      platform: en ? 'Phone · Old device' : '手机 · 旧设备',
      kind: DeviceKind.Phone,
      ip: '100.77.8.41',
      dnsName: 'spare.tailnet-demo.ts.net',
      online: false,
      latencyMs: 0,
      lastSeen: twoHours,
      keyExpiry: '2026-12-30'
    },
    {
      id: 'win',
      name: en ? 'Office Windows' : '办公室 Windows',
      platform: en ? 'Computer · Windows' : '电脑 · Windows',
      kind: DeviceKind.Computer,
      ip: '100.92.31.4',
      dnsName: 'win.tailnet-demo.ts.net',
      online: false,
      latencyMs: 0,
      lastSeen: yesterday,
      keyExpiry: '2027-05-02'
    }
  ];
}

export function previewAccount(loginMethod: string): MeshAccount {
  return {
    loginName: isEn() ? "Chen's Tailscale account" : 'Chen 的 Tailscale 账号',
    tailnet: PREVIEW_TAILNET,
    loginMethod: loginMethod
  };
}

export function loginMethodLabel(method: string): string {
  const en = isEn();
  if (method === 'browser') {
    return en ? 'Browser authorization' : '浏览器授权';
  }
  if (method === 'authkey') {
    return 'auth key';
  }
  return method;
}
