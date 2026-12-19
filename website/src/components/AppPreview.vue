<script setup>
import { computed, onBeforeUnmount, ref } from 'vue'
import IconBase from './IconBase.vue'
import { DEVICES } from '../data/devices.js'

const props = defineProps({
  layout: { type: String, default: 'wide' },
})

const status = ref('connected')
const selectedId = ref('nas')
const copiedId = ref(null)
const announcement = ref('')
let connectTimer = null
let copyTimer = null

const onlineCount = computed(() => DEVICES.filter((device) => device.online).length)

const STATE_COPY = {
  connected: { label: '已连接', detail: '私人网络正在工作' },
  connecting: { label: '连接中…', detail: '正在与 tailnet 建立连接' },
  disconnected: { label: '未连接', detail: '打开开关，回到你的私人网络' },
}

const stateLabel = computed(() => STATE_COPY[status.value].label)
const stateDetail = computed(() => STATE_COPY[status.value].detail)
const switchLabel = computed(() => {
  if (status.value === 'connecting') return '取消连接'
  return status.value === 'connected' ? '断开私人网络' : '连接私人网络'
})
const listMeta = computed(() => {
  if (status.value === 'disconnected') return `上次可见 ${onlineCount.value} 台在线`
  return `${onlineCount.value} 台在线 · 共 ${DEVICES.length} 台`
})

function toggleConnection() {
  if (status.value === 'connecting') {
    clearTimeout(connectTimer)
    status.value = 'disconnected'
    return
  }
  if (status.value === 'connected') {
    clearTimeout(connectTimer)
    status.value = 'disconnected'
    return
  }
  status.value = 'connecting'
  connectTimer = setTimeout(() => { status.value = 'connected' }, 1400)
}

function selectDevice(id) {
  selectedId.value = selectedId.value === id ? null : id
}

async function copyIp(device) {
  let ok = false
  try {
    if (navigator.clipboard && window.isSecureContext) {
      await navigator.clipboard.writeText(device.ip)
      ok = true
    }
  } catch (error) { ok = false }
  if (!ok) {
    const field = document.createElement('textarea')
    field.value = device.ip
    field.setAttribute('readonly', '')
    field.style.position = 'fixed'
    field.style.opacity = '0'
    document.body.appendChild(field)
    field.select()
    try { ok = document.execCommand('copy') } catch (error) { ok = false }
    field.remove()
  }
  if (!ok) return
  copiedId.value = device.id
  announcement.value = `已复制 ${device.name} 的 IP ${device.ip}`
  clearTimeout(copyTimer)
  copyTimer = setTimeout(() => {
    if (copiedId.value === device.id) copiedId.value = null
    announcement.value = ''
  }, 1800)
}

onBeforeUnmount(() => {
  clearTimeout(connectTimer)
  clearTimeout(copyTimer)
})
</script>

<template>
  <div class="app" :class="layout === 'phone' ? 'app--mobile' : 'app--wide'" :data-status="status" role="region" aria-label="YMesh 应用界面预览，演示数据">
    <div v-if="layout === 'phone'" class="phonebar" aria-hidden="true">
      <span class="phonebar__time">20:45</span>
      <span class="phonebar__island"></span>
      <span class="phonebar__icons"><IconBase name="signal" /><IconBase name="wifi" /><IconBase name="battery" /></span>
    </div>

    <div class="app__head">
      <div class="app__title">
        <span class="app__logo"><img src="/icon-128.png" alt="" width="32" height="32" /></span>
        <div><p class="app__eyebrow">YOUR PRIVATE NETWORK</p><p class="app__name">我的私人网络</p></div>
      </div>
      <button class="power" type="button" role="switch" :aria-checked="status !== 'disconnected'" :aria-label="switchLabel" :aria-busy="status === 'connecting'" @click="toggleConnection">
        <span class="power__thumb"></span>
      </button>
    </div>

    <div class="app__state">
      <div class="app__state-main"><span class="app__state-dot" aria-hidden="true"></span><strong>{{ stateLabel }}</strong></div>
      <p>{{ stateDetail }}</p>
    </div>

    <div class="app__list-head">
      <p class="app__section-title">设备</p>
      <span class="mono">{{ listMeta }}</span>
    </div>

    <ul class="app__list">
      <li v-for="device in DEVICES" :key="device.id" :class="{ 'is-selected': selectedId === device.id, 'is-offline': !device.online }">
        <button class="device" type="button" :aria-expanded="selectedId === device.id" :aria-controls="`device-detail-${device.id}`" @click="selectDevice(device.id)">
          <span class="device__icon"><IconBase :name="device.icon" /></span>
          <span class="device__main"><strong>{{ device.name }}</strong><code>{{ device.ip }}</code></span>
          <span class="device__meta">
            <span class="device__state"><i aria-hidden="true"></i>{{ device.online ? '在线' : '离线' }}</span>
            <span class="device__latency">{{ device.online ? `${device.latency} ms` : '—' }}</span>
          </span>
        </button>
        <div v-if="selectedId === device.id" :id="`device-detail-${device.id}`" class="device-detail">
          <div class="device-detail__cell device-detail__cell--ip">
            <span>tailnet 地址</span>
            <div>
              <code>{{ device.ip }}</code>
              <button class="copy-btn" :class="{ 'is-copied': copiedId === device.id }" type="button" :aria-label="`复制 ${device.name} 的 IP 地址 ${device.ip}`" @click="copyIp(device)">
                <IconBase :name="copiedId === device.id ? 'check' : 'copy'" /><span>{{ copiedId === device.id ? '已复制' : '复制 IP' }}</span>
              </button>
            </div>
          </div>
          <div class="device-detail__cell">
            <span>{{ device.online ? '延迟' : '上次在线' }}</span>
            <strong>{{ device.online ? `${device.latency} ms` : device.lastSeen }}</strong>
          </div>
          <div class="device-detail__cell">
            <span>密钥过期</span>
            <strong>{{ device.expiry }}</strong>
          </div>
        </div>
      </li>
    </ul>

    <div class="app__foot">
      <span class="app__account"><span class="app__avatar" aria-hidden="true">C</span>Chen 的 Tailscale 账号</span>
      <span class="app__foot-demo">演示数据</span>
    </div>
    <span class="sr-only" role="status">{{ announcement }}</span>
  </div>
</template>
