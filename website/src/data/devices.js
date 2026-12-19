// 概念预览的演示数据，不代表真实连接状态或真实用户设备。
export const DEVICES = [
  { id: 'nas', name: '家的 NAS', type: '存储 · Linux', icon: 'server', ip: '100.105.133.113', online: true, latency: 12, expiry: '2027-03-18', lastSeen: '现在' },
  { id: 'phone', name: 'Chen 的 Mate 70', type: '手机 · HarmonyOS', icon: 'phone', ip: '100.64.0.12', online: true, latency: 28, expiry: '2027-01-22', lastSeen: '现在' },
  { id: 'tablet', name: 'MatePad Pro', type: '平板 · HarmonyOS', icon: 'tablet', ip: '100.64.0.18', online: true, latency: 34, expiry: '2027-04-09', lastSeen: '现在' },
  { id: 'mac', name: '书房的 Mac', type: '电脑 · macOS', icon: 'laptop', ip: '100.88.14.6', online: true, latency: 8, expiry: '2027-02-15', lastSeen: '现在' },
  { id: 'spare', name: '备用机', type: '手机 · 旧设备', icon: 'phone', ip: '100.77.8.41', online: false, latency: null, expiry: '2026-12-30', lastSeen: '2 小时前' },
  { id: 'win', name: '办公室 Windows', type: '电脑 · Windows', icon: 'desktop', ip: '100.92.31.4', online: false, latency: null, expiry: '2027-05-02', lastSeen: '昨天 18:40' },
]

// 六节点概念图的位置与尺寸（对应定版图标的六个绿节点）。
export const NET_NODES = [
  { id: 'nas', x: 20.833, y: 19.286, d: 12.67, x2: 125, y2: 108 },
  { id: 'phone', x: 81, y: 12.857, d: 8, x2: 486, y2: 72 },
  { id: 'spare', x: 8.667, y: 50.893, d: 6, x2: 52, y2: 285 },
  { id: 'mac', x: 86.667, y: 54.464, d: 14, x2: 520, y2: 305 },
  { id: 'tablet', x: 24.667, y: 80.714, d: 15.33, x2: 148, y2: 452 },
  { id: 'win', x: 68.333, y: 84.286, d: 8.67, x2: 410, y2: 472 },
]

export function netDeviceMeta(device) {
  return device.online ? `在线 · 延迟 ${device.latency} ms` : `离线 · 上次在线 ${device.lastSeen}`
}
