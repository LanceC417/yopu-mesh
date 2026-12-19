<script setup>
import IconBase from './IconBase.vue'
const devices = [
  { id: 'phone', icon: 'phone', name: '鸿蒙手机', ip: '100.64.0.11', self: true },
  { id: 'nas', icon: 'server', name: '家里的 NAS', ip: '100.64.0.12' },
  { id: 'computer', icon: 'laptop', name: '家里的电脑', ip: '100.64.0.13' },
  { id: 'tablet', icon: 'tablet', name: '平板', ip: '100.64.0.14', offline: true },
  { id: 'spare', icon: 'phone', name: '备用手机', ip: '100.64.0.15', offline: true },
]
</script>
<template>
  <figure class="app app--mobile ymesh-screen" aria-label="鸿蒙应用设备页示意，非交互界面">
    <div class="phonebar" aria-hidden="true">
      <span class="phonebar__time">23:21</span>
      <span class="phonebar__island"></span>
      <span class="phonebar__icons"><IconBase name="signal" /><IconBase name="wifi" /><IconBase name="battery" /></span>
    </div>
    <div class="app__head">
      <div class="app__title">
        <span class="app__logo"><img src="/icon-128.png" alt="" width="40" height="40" /></span>
        <div><p class="app__eyebrow">YOUR PRIVATE NETWORK</p><p class="app__name">家庭网络</p></div>
      </div>
      <span class="screen-gear" aria-hidden="true">⚙</span>
    </div>
    <div class="app__state ymesh-screen__state">
      <div><div class="app__state-main"><span class="app__state-dot" aria-hidden="true"></span><strong>已连接</strong></div><p>本设备已接入 Tailscale 组网</p></div>
      <span class="screen-power" aria-hidden="true"><i></i></span>
    </div>
    <div class="app__list-head"><p class="app__section-title">设备</p><span>3 台在线 · 共 5 台</span></div>
    <ul class="app__list">
      <li v-for="device in devices" :key="device.id" :class="{ 'is-offline': device.offline }">
        <div class="device">
          <span class="device__icon" aria-hidden="true"><IconBase :name="device.icon" /></span>
          <span class="device__main"><strong>{{ device.name }} <small v-if="device.self">本机</small></strong><code>{{ device.ip }}</code></span>
          <span class="device__meta"><span class="device__state"><i aria-hidden="true"></i>{{ device.offline ? '离线' : '在线' }}</span><span class="device__latency">—</span></span>
          <span aria-hidden="true">›</span>
        </div>
      </li>
    </ul>
    <figcaption class="sr-only">静态界面示意，显示五台示例设备，不连接您的网络。</figcaption>
  </figure>
</template>
