<script setup>
import AppPreview from './AppPreview.vue'
import IconBase from './IconBase.vue'
import { releaseStatus } from '../data/content.js'
</script>
<template>
  <section id="top" class="hero">
    <div class="hero__backdrop" aria-hidden="true"><div class="hero__grid"></div><div class="hero__glow"></div></div>
    <div class="container hero__inner">
      <div class="hero__copy">
        <p class="hero__eyebrow"><span class="signal-dot" aria-hidden="true"></span>YOPU组网 / YMesh · 第三方鸿蒙客户端</p>
        <h1 class="hero__title"><span class="hero__line">出门在外，</span><span class="hero__line">也能访问</span><span class="hero__line"><em class="serif-accent">家里的设备</em><span class="hero__period">。</span></span></h1>
        <div class="hero__lead"><p>YOPU组网是一个第三方鸿蒙 Tailscale 客户端。把手机加入你的私人网络，就能在外面访问已加入同一网络、且允许你访问的 NAS 和电脑。</p><p class="hero__lead-sub">{{ releaseStatus() }}</p></div>
        <div class="hero__actions">
          <a class="btn btn--primary" href="#concept">看看能做什么<IconBase name="arrow-down" /></a>
          <a class="btn btn--text" href="#account">怎么连接<IconBase name="arrow-right" /></a>
        </div>
        <ul class="hero__meta" aria-label="使用要点">
          <li><span class="hero__meta-k mono">设备</span><span class="hero__meta-v">HarmonyOS</span></li>
          <li><span class="hero__meta-k mono">账号</span><span class="hero__meta-v">使用已有的 Tailscale 账号</span></li>
        </ul>
      </div>
      <div id="preview" class="hero__visual">
        <div class="orbit orbit--one" aria-hidden="true"></div><div class="orbit orbit--two" aria-hidden="true"></div>
        <div class="preview-wrap">
          <div class="preview-toolbar"><div class="preview-toolbar__label"><span>应用界面</span><span class="preview-toolbar__sub">设备页</span></div></div>
          <div class="preview-stage" data-layout="phone"><AppPreview /></div>
          <p class="preview-note"><IconBase name="info" /><span>根据鸿蒙应用重绘。设备和地址均为示例，网页不会连接设备。</span></p>
        </div>
      </div>
    </div>
  </section>
</template>
