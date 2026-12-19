<script setup>
import IconBase from './IconBase.vue'
import { releaseStatus } from '../data/content.js'
const features = [
  { title: '连接已有的私人网络', text: '在浏览器里授权，或用管理员给的加入密钥。' },
  { title: '找设备、查地址', text: '看哪些设备在线，打开详情查看地址，并可复制地址。' },
  { title: '选择是否自动重连', text: '设置里可调整重连和后台连接；效果取决于系统和网络。' },
]
const limits = [
  ['不代替文件或远程桌面应用。','Does not replace file or remote desktop apps.'],
  ['不会让普通上网流量走家里的网络。','Does not send regular internet traffic through your home network.'],
  ['不能与另一个系统 VPN 同时开启。','Cannot run alongside another system VPN.'],
]
</script>
<template>
  <section id="scope" class="section scope">
    <div class="container">
      <div class="section-head"><span class="section-head__index"><i aria-hidden="true"></i>03 / 现在能用吗</span></div>
      <div class="scope__intro"><h2 class="display">还在开发，<br /><em>暂未开放下载。</em></h2><p class="scope__lead">鸿蒙开发版已接入连接和设备列表。网络稳定性和更多设备还在测试，不建议用于生产或敏感用途。</p></div>
      <div class="scope-grid">
        <div class="scope-card scope-card--in"><div class="scope-card__head"><h3>目前已有</h3></div><ul class="check-list"><li v-for="item in features" :key="item.title[0]"><span class="check-icon"><IconBase name="check" /></span><div><strong>{{ item.title }}</strong><span>{{ item.text }}</span></div></li></ul></div>
        <div class="scope-card scope-card--out"><div class="scope-card__head"><h3>使用前要知道</h3></div><ul class="minus-list"><li v-for="item in limits" :key="item[0]"><span>{{ item }}</span></li></ul><p class="scope-card__foot">{{ releaseStatus() }} <a href="#faq">查看常见问题</a></p></div>
      </div>
    </div>
  </section>
</template>
