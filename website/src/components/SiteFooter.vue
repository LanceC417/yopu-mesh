<script setup>
import IconBase from './IconBase.vue'
import { releaseStatus } from '../data/content.js'
</script>
<template>
  <footer class="site-footer"><div class="container">
    <div class="footer__cta"><div class="footer__copy"><h2>你的私人网络，<br /><em>带在身边。</em></h2><p>{{ releaseStatus() }}</p></div><div class="footer__actions"><a class="btn btn--primary" href="#faq">查看常见问题<IconBase name="arrow-up-right" /></a><a class="btn btn--outline" href="#preview">回到应用界面<IconBase name="arrow-up" /></a></div></div>
    <div class="footer__divider"></div><div class="footer__bottom"><div class="footer__brand"><img src="/icon-128.png" alt="" width="44" height="44" /><div><strong>YOPU组网 / YMesh</strong></div></div><div class="footer__legal"><p>YMesh 是第三方应用，与 Tailscale, Inc. 无关联。</p><p><a href="/privacy.html" style="color: var(--mint); text-decoration: underline; text-underline-offset: .2em">隐私政策</a> · <a href="https://github.com/LanceC417/yopu-mesh" style="color: var(--mint); text-decoration: underline; text-underline-offset: .2em">GitHub 源码 · BSD-3-Clause</a></p></div></div>
    <p class="footer__wordmark" aria-hidden="true">YMESH</p>
  </div></footer>
</template>
