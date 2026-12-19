<script setup>
import { ref } from 'vue'
import IconBase from './IconBase.vue'
import { FAQS, REPO_URL } from '../data/content.js'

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
        <span class="section-head__index"><i aria-hidden="true"></i>05 / 常见问题</span>
        <span class="section-head__kicker mono">QUESTIONS, ANSWERED PLAINLY</span>
      </div>

      <div class="faq__grid">
        <div class="faq__intro">
          <h2 class="display display--dark">关于它是什么，<br />先把话说<em>清楚</em>。</h2>
          <p>尤其是账号、归属和现阶段能做到什么。如果这里没有回答你的疑问，欢迎到 GitHub 开 issue 讨论。</p>
          <a class="btn btn--outline" :href="REPO_URL" target="_blank" rel="noopener noreferrer">在 GitHub 看仓库<IconBase name="arrow-up-right" /></a>
        </div>

        <div class="faq__list">
          <article v-for="(item, index) in FAQS" :key="item.q" class="faq-item" :class="{ 'is-open': isOpen(index) }">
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
