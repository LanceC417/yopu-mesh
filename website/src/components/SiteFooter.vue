<script setup>
import IconBase from './IconBase.vue'
import { REPO_URL } from '../data/content.js'
</script>

<template>
  <footer class="site-footer">
    <div class="container">
      <div class="footer__cta">
        <div class="footer__copy">
          <p class="footer__eyebrow"><i aria-hidden="true"></i>OPEN SOURCE · LONG-TERM PROJECT</p>
          <h2>先把设备连好，<br />再把路走<em>长</em>。</h2>
          <p>个人开源 · 非商业 · 长期生态补齐工程。当前仍在早期骨架阶段。</p>
        </div>
        <div class="footer__actions">
          <a class="btn btn--primary" :href="REPO_URL" target="_blank" rel="noopener noreferrer">在 GitHub 看源码<IconBase name="arrow-up-right" /></a>
          <a class="btn btn--outline" href="#preview">回到界面预览<IconBase name="arrow-up" /></a>
        </div>
      </div>
      <div class="footer__divider"></div>
      <div class="footer__bottom">
        <div class="footer__brand">
          <img src="/icon-128.png" alt="" width="44" height="44" />
          <div><strong>YOPU组网 / YMesh</strong><span class="mono">YOPU-MESH · PRIVATE NETWORK FOR YOUR DEVICES</span></div>
        </div>
        <div class="footer__legal">
          <p>YMesh 是非官方开源项目，与 Tailscale, Inc. 无关联。文中提及的 Tailscale 为其权利人的商标，此处仅作指示性说明。</p>
          <p>页面中的界面、设备与连接状态均为概念预览的演示内容，不代表已交付功能；请勿将当前版本用于生产环境。</p>
        </div>
      </div>
      <p class="footer__wordmark" aria-hidden="true">YMESH</p>
    </div>
  </footer>
</template>
