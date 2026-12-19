<script setup>
import { ref } from 'vue'
import IconBase from './IconBase.vue'
import { faqs } from '../data/content.js'

const openItems = ref([0])
const isOpen = (index) => openItems.value.includes(index)
function toggle(index) {
  openItems.value = isOpen(index) ? openItems.value.filter((item) => item !== index) : [...openItems.value, index]
}
</script>

<template>
  <section id="faq" class="section faq">
    <div class="faq__glow" aria-hidden="true"></div>
    <div class="container">
      <div class="section-head section-head--dark">
        <span class="section-head__index"><i aria-hidden="true"></i>04 / 常见问题</span>

      </div>

      <div class="faq__grid">
        <div class="faq__intro">
          <h2 class="display display--dark">常见问题<br /><em>使用前先看看。</em></h2>
          <p>了解怎么登录、能连接什么，以及当前的下载状态。</p>
          <a class="btn btn--outline" href="#scope">查看下载状态<IconBase name="arrow-up-right" /></a>
        </div>

        <div class="faq__list">
          <article v-for="(item, index) in faqs()" :key="item.q" class="faq-item" :class="{ 'is-open': isOpen(index) }">
            <h3>
              <button :id="`faq-q-${index}`" class="faq-item__q" type="button" :aria-expanded="isOpen(index)" :aria-controls="`faq-a-${index}`" @click="toggle(index)">
                <span>{{ item.q }}</span>
                <span class="faq-item__icon" aria-hidden="true"><IconBase name="chevron-down" /></span>
              </button>
            </h3>
            <div :id="`faq-a-${index}`" class="faq-item__panel" role="region" :aria-labelledby="`faq-q-${index}`" :hidden="!isOpen(index)">
              <p>{{ item.a }}</p>
            </div>
          </article>
        </div>
      </div>
    </div>
  </section>
</template>
