<script setup>
import IconSprite from './components/IconSprite.vue'
import SiteHeader from './components/SiteHeader.vue'
import HeroSection from './components/HeroSection.vue'
import AccountSection from './components/AccountSection.vue'
import ConceptSection from './components/ConceptSection.vue'
import DesignSection from './components/DesignSection.vue'
import ScopeSection from './components/ScopeSection.vue'
import FaqSection from './components/FaqSection.vue'
import SiteFooter from './components/SiteFooter.vue'
</script>

<template>
  <IconSprite />
  <a class="skip-link" href="#main">跳到主要内容</a>
  <SiteHeader />
  <main id="main" tabindex="-1">
    <HeroSection />
    <AccountSection />
    <ConceptSection />
    <DesignSection />
    <ScopeSection />
    <FaqSection />
  </main>
  <SiteFooter />
</template>
