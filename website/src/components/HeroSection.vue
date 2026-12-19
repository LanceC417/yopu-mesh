<script setup>
import { ref } from 'vue'
import AppPreview from './AppPreview.vue'
import IconBase from './IconBase.vue'

const layout = ref(window.matchMedia('(max-width: 720px)').matches ? 'phone' : 'wide')
</script>

<template>
  <section id="top" class="hero">
    <div class="hero__backdrop" aria-hidden="true"><div class="hero__grid"></div><div class="hero__glow"></div></div>
    <div class="container hero__inner">
      <div class="hero__copy">
        <p class="hero__eyebrow"><span class="signal-dot" aria-hidden="true"></span><span>YOPU组网 / YMESH</span><span class="hero__eyebrow-sep" aria-hidden="true"></span><span>非官方 · 鸿蒙原生客户端</span></p>
        <h1 class="hero__title">
          <span class="hero__line">把设备组成</span>
          <span class="hero__line">只有你能访问的</span>
          <span class="hero__line"><em class="serif-accent">私人网络</em><span class="hero__period">。</span></span>
        </h1>
        <div class="hero__lead">
          <p>YMesh 是<strong>兼容 Tailscale 网络的鸿蒙原生客户端</strong>。用你已有的 <span class="nowrap">Tailscale 账号</span>或 auth key，把自己的设备加入同一个 tailnet。</p>
          <p class="hero__lead-sub">没有独立的 YOPU 账号，也不自建协调服务器。</p>
        </div>
        <div class="hero__actions">
          <a class="btn btn--primary" href="#account">它如何登录<IconBase name="arrow-down" /></a>
          <a class="btn btn--text" href="#preview">直接看界面<IconBase name="arrow-right" /></a>
        </div>
        <ul class="hero__meta" aria-label="项目要点">
          <li><span class="hero__meta-k mono">官方上游</span><span class="hero__meta-v">tailscale-rs</span></li>
          <li><span class="hero__meta-k mono">加入方式</span><span class="hero__meta-v">已有账号或 auth key</span></li>
          <li><span class="hero__meta-k mono">账号体系</span><span class="hero__meta-v"><i class="meta-dot" aria-hidden="true"></i>无独立 YOPU 账号</span></li>
        </ul>
      </div>

      <div id="preview" class="hero__visual">
        <div class="orbit orbit--one" aria-hidden="true"></div>
        <div class="orbit orbit--two" aria-hidden="true"></div>
        <span class="orbit-node orbit-node--a" aria-hidden="true"></span>
        <span class="orbit-node orbit-node--b" aria-hidden="true"></span>
        <div class="preview-wrap">
          <div class="preview-toolbar">
            <div class="preview-toolbar__label"><span class="live-dot" aria-hidden="true"></span><span>界面预览</span><span class="preview-toolbar__sub">概念 · 演示数据</span></div>
            <div class="view-switch" role="group" aria-label="切换预览布局">
              <button class="view-switch__btn" :class="{ 'is-active': layout === 'wide' }" type="button" :aria-pressed="layout === 'wide'" @click="layout = 'wide'"><IconBase name="devices" />宽屏</button>
              <button class="view-switch__btn" :class="{ 'is-active': layout === 'phone' }" type="button" :aria-pressed="layout === 'phone'" @click="layout = 'phone'"><IconBase name="phone" />手机</button>
            </div>
          </div>
          <div class="preview-stage" :data-layout="layout">
            <span class="preview-stage__halo" aria-hidden="true"></span>
            <AppPreview :layout="layout" />
          </div>
          <p class="preview-note"><IconBase name="info" /><span>这是界面概念预览，设备与连接状态均为演示数据；目前尚无可下载版本。</span></p>
        </div>
      </div>
    </div>
  </section>
</template>
