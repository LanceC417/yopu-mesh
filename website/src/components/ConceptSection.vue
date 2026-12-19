<script setup>
import { computed, ref } from 'vue'
import IconBase from './IconBase.vue'
import { DEVICES, NET_NODES, netDeviceMeta } from '../data/devices.js'
import { PRINCIPLES } from '../data/content.js'

const activeId = ref('nas')
const deviceMap = Object.fromEntries(DEVICES.map((device) => [device.id, device]))
const activeDevice = computed(() => deviceMap[activeId.value])
const activeIndex = computed(() => NET_NODES.findIndex((node) => node.id === activeId.value))
</script>

<template>
  <section id="concept" class="section section--paper concept">
    <div class="container">
      <div class="section-head">
        <span class="section-head__index"><i aria-hidden="true"></i>02 / 定位</span>
        <span class="section-head__kicker mono">PRIVATE NETWORK, NOT PUBLIC ACCESS</span>
      </div>

      <div class="concept__intro">
        <h2 class="display">组网是动作，<br /><em>私人网络</em>是结果与归属。</h2>
        <div class="concept__copy">
          <p>对普通人来说，YOPU组网更像是在<strong>部署一张自己的局域网</strong>：手机、平板、电脑和 NAS 都在里面，只有你能访问。</p>
          <p>它不负责把你送进另一个公网。它在互联网之上搭一张只属于你的网，让你的设备认出彼此、抵达彼此。</p>
        </div>
      </div>

      <div class="concept__grid">
        <ol class="principles">
          <li v-for="principle in PRINCIPLES" :key="principle.num">
            <span class="principles__num mono">{{ principle.num }}</span>
            <div><h3>{{ principle.title }}</h3><p>{{ principle.text }}</p></div>
          </li>
        </ol>

        <div class="network-card">
          <div class="network-card__head">
            <span class="mono">YOUR PRIVATE NETWORK</span>
            <span class="network-card__hint">点击节点查看设备</span>
          </div>
          <div class="constellation" role="group" aria-label="六台设备围绕私人网络的示意，可点击或聚焦节点查看">
            <svg class="constellation__lines" viewBox="0 0 600 560" aria-hidden="true">
              <line v-for="node in NET_NODES" :key="node.id" class="net-line" :class="{ 'is-active': activeId === node.id }" x1="300" y1="280" :x2="node.x2" :y2="node.y2" />
              <line v-for="node in NET_NODES" :key="`pulse-${node.id}`" class="net-pulse" :class="{ 'is-active': activeId === node.id }" x1="300" y1="280" :x2="node.x2" :y2="node.y2" />
            </svg>
            <div class="net-center" aria-hidden="true"><span class="net-center__dot"></span><span class="net-center__label">你的私人网络</span></div>
            <button v-for="node in NET_NODES" :key="node.id" class="net-node" :class="[`net-node--${node.id}`, { 'is-active': activeId === node.id }]" :style="{ '--x': `${node.x}%`, '--y': `${node.y}%`, '--d': `${node.d}cqw` }" type="button" :aria-pressed="activeId === node.id" :aria-label="`${deviceMap[node.id].name}，${netDeviceMeta(deviceMap[node.id])}`" @click="activeId = node.id" @mouseenter="activeId = node.id" @focus="activeId = node.id">
              <span class="net-node__dot"></span>
              <span class="net-node__tag" aria-hidden="true"><strong>{{ deviceMap[node.id].name }}</strong><span class="mono">{{ netDeviceMeta(deviceMap[node.id]) }}</span></span>
            </button>
          </div>
          <div class="net-info" :class="{ 'is-offline': !activeDevice.online }" aria-live="polite">
            <div class="net-info__row">
              <span class="net-info__index mono">NODE {{ String(activeIndex + 1).padStart(2, '0') }} / 06</span>
              <span class="net-info__status"><i aria-hidden="true"></i>{{ activeDevice.online ? '在线' : '离线' }}</span>
            </div>
            <div class="net-info__main"><strong>{{ activeDevice.name }}</strong><span>{{ activeDevice.type }}</span></div>
            <div class="net-info__meta">
              <span class="mono">{{ activeDevice.ip }}</span>
              <span>{{ activeDevice.online ? `延迟 ${activeDevice.latency} ms` : `上次在线 ${activeDevice.lastSeen}` }}</span>
            </div>
          </div>
        </div>
      </div>
    </div>
  </section>
</template>
