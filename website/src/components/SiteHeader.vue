<script setup>
import { onBeforeUnmount, onMounted, ref, watch } from 'vue'
import IconBase from './IconBase.vue'
import { NAV_ITEMS } from '../data/content.js'

const scrolled = ref(false)
const menuOpen = ref(false)

function onScroll() {
  scrolled.value = window.scrollY > 12
}

function onKeydown(event) {
  if (event.key === 'Escape') menuOpen.value = false
}

onMounted(() => {
  onScroll()
  window.addEventListener('scroll', onScroll, { passive: true })
  window.addEventListener('keydown', onKeydown)
})

watch(menuOpen, (open) => {
  document.body.style.overflow = open ? 'hidden' : ''
})

onBeforeUnmount(() => {
  window.removeEventListener('scroll', onScroll)
  window.removeEventListener('keydown', onKeydown)
  document.body.style.overflow = ''
})
</script>

<template>
  <header class="site-header" :class="{ 'is-scrolled': scrolled, 'menu-open': menuOpen }">
    <div class="container site-header__inner">
      <a class="brand" href="#top" aria-label="YOPU组网 YMesh 首页" @click="menuOpen = false">
        <img class="brand__icon" src="/icon-128.png" alt="" width="36" height="36" />
        <span class="brand__text"><span class="brand__cn">YOPU组网</span><span class="brand__en">YMESH</span></span>
      </a>
      <nav class="site-nav" aria-label="主要导航">
        <a v-for="item in NAV_ITEMS" :key="item.href" :href="item.href">{{ item.label }}</a>
      </nav>
      <div class="site-header__actions">
        <a class="header-cta" href="#preview" @click="menuOpen = false"><span class="header-cta__dot" aria-hidden="true"></span>界面预览</a>
        <button class="menu-toggle" type="button" aria-label="导航菜单" :aria-expanded="menuOpen" aria-controls="mobile-nav" @click="menuOpen = !menuOpen">
          <IconBase name="menu" /><IconBase name="close" />
        </button>
      </div>
    </div>
    <nav id="mobile-nav" class="mobile-nav" aria-label="移动端导航" :hidden="!menuOpen">
      <a v-for="(item, index) in NAV_ITEMS" :key="item.href" :href="item.href" @click="menuOpen = false">
        <span>{{ item.label }}</span><span class="mono">0{{ index + 1 }}</span>
      </a>
    </nav>
  </header>
</template>
