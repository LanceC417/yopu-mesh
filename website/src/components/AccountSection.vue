<script setup>
import IconBase from './IconBase.vue'
const steps = [
 { icon:'devices', title: '让家里的设备先加入网络', text: '在 NAS 或电脑上完成 Tailscale 设置，让它们加入你的私人网络。' },
 { icon:'key', title: '在鸿蒙手机上加入同一个网络', text: '用已有的 Tailscale 账号在浏览器里授权，或使用管理员给你的加入密钥。不用另注册有谱账号。' },
 { icon:'network', title: '找到要访问的设备', text: '连接后，在设备页查看地址。用相应的文件或远程桌面应用打开设备提供的服务。' },
]
</script>
<template>
  <section id="account" class="section account">
    <div class="account__glow" aria-hidden="true"></div>
    <div class="container">
      <div class="section-head section-head--dark"><span class="section-head__index"><i aria-hidden="true"></i>02 / 怎么连接</span></div>
      <div class="account__intro"><h2 class="display display--dark">接入你已有的<br /><em>私人网络。</em></h2><div class="account__lead"><p>如果你已经在用 Tailscale，不用迁移设备，也不用新建一个网络。</p></div></div>
      <div class="account-flow">
        <div class="account-flow__head"><span>连接步骤</span></div>
        <ol class="flow-steps"><li v-for="(step, i) in steps" :key="step.icon" class="flow-step"><span class="flow-step__icon"><IconBase :name="step.icon" /></span><div class="flow-step__body"><span class="mono">0{{ i + 1 }}</span><strong>{{ step.title }}</strong><p>{{ step.text }}</p></div></li></ol>
      </div>
    </div>
  </section>
</template>
