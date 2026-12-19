<script setup>
import { ref, computed } from 'vue'
import IconBase from './IconBase.vue'
const examples = [
 { icon:'server', label: '家里的 NAS', text: '在外面用支持相应文件服务的应用，打开 NAS 上允许你访问的文件。' },
 { icon:'laptop', label: '家里的电脑', text: '电脑开着、已加入私人网络时，可以用适合的远程桌面工具访问它。' },
 { icon:'phone', label: '你的鸿蒙手机', text: '用 YOPU组网把手机接入同一个网络。你的设备不需要开放公网端口。' },
]
const active = ref(0)
const example = computed(() => examples[active.value])
</script>
<template>
  <section id="concept" class="section section--paper concept">
    <div class="container">
      <div class="section-head"><span class="section-head__index"><i aria-hidden="true"></i>01 / 能做什么</span></div>
      <div class="concept__intro"><h2 class="display">离开家，<br /><em>也能连回去。</em></h2><p class="concept__copy">家里的设备仍在家里。把它们加入同一个私人网络，出门后也能从手机访问，不必把设备公开到互联网上。</p></div>
      <div class="concept__grid">
        <ol class="principles">
          <li v-for="(item, i) in examples" :key="item.icon"><span class="principles__num mono">0{{ i + 1 }}</span><div><h3>{{ item.label }}</h3><p>{{ item.text }}</p></div></li>
        </ol>
        <div class="network-card use-example">
          <div class="network-card__head"><span class="mono">使用示例</span><span class="network-card__hint">选择一个设备</span></div>
          <div class="use-example__options" role="group" aria-label="示例设备"><button v-for="(item, i) in examples" :key="item.icon" type="button" :aria-pressed="active === i" @click="active = i"><IconBase :name="item.icon" />{{ item.label }}</button></div>
          <div class="net-info" aria-live="polite"><div class="net-info__main"><strong>{{ example.label }}</strong></div><p>{{ example.text }}</p></div>
        </div>
      </div>
    </div>
  </section>
</template>
