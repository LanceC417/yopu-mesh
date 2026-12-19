<script setup>
import IconBase from './IconBase.vue'
import { NOTICES, ROADMAP, SCOPE_IN, SCOPE_OUT } from '../data/content.js'
</script>

<template>
  <section id="scope" class="section scope">
    <div class="container">
      <div class="section-head">
        <span class="section-head__index"><i aria-hidden="true"></i>04 / 边界与路线</span>
        <span class="section-head__kicker mono">WHAT IT IS · WHAT IT IS NOT</span>
      </div>

      <div class="scope__intro">
        <h2 class="display">先把设备连好，<br />其余的<em>跟着上游走</em>。</h2>
        <p class="scope__lead">这是一项个人开源的长期工程，不是两周速成的验证 demo，也不是另一个 Tailscale 核心引擎。第一版只做能让自己的设备互相抵达的最小范围。</p>
      </div>

      <div class="scope-grid">
        <div class="scope-card scope-card--in">
          <div class="scope-card__head">
            <span class="scope-card__label mono">MVP · 第一版做这些</span>
            <h3>最小、但完整的第一版。</h3>
            <span class="scope-card__badge">{{ SCOPE_IN.length }} 项基础能力</span>
          </div>
          <ul class="check-list">
            <li v-for="item in SCOPE_IN" :key="item.title">
              <span class="check-icon"><IconBase name="check" /></span>
              <div><strong>{{ item.title }}</strong><span>{{ item.text }}</span></div>
            </li>
          </ul>
        </div>

        <div class="scope-card scope-card--out">
          <div class="scope-card__head">
            <span class="scope-card__label mono">NOT IN V1 · 第一版不做</span>
            <h3>不做的，也写清楚。</h3>
            <span class="scope-card__badge scope-card__badge--dark">边界即承诺</span>
          </div>
          <ul class="minus-list">
            <li v-for="item in SCOPE_OUT" :key="item.title"><span>{{ item.title }}</span><em>{{ item.tag }}</em></li>
          </ul>
          <p class="scope-card__foot">能提给官方 tailscale-rs 的功能尽量提 PR；只有鸿蒙端才有意义的东西，才留在 YMesh。</p>
        </div>
      </div>

      <div class="roadmap-wrap">
        <div class="roadmap-head"><h3>从骨架到真机，一步一步来。</h3><span class="mono">ROADMAP · 5 PHASES</span></div>
        <ol class="roadmap">
          <li v-for="step in ROADMAP" :key="step.title" class="roadmap__step" :class="step.state">
            <span class="roadmap__dot" aria-hidden="true"></span>
            <span class="roadmap__phase mono">{{ step.phase }}</span>
            <h4>{{ step.title }}</h4>
            <p>{{ step.text }}</p>
          </li>
        </ol>
      </div>

      <div class="notice">
        <div class="notice__head">
          <div class="notice__title"><span class="notice__icon"><IconBase name="info" /></span><h3>使用前须知</h3></div>
          <span class="notice__tag mono">BEFORE YOU TRY</span>
        </div>
        <div class="notice__grid">
          <div v-for="item in NOTICES" :key="item.title"><h4>{{ item.title }}</h4><p>{{ item.text }}</p></div>
        </div>
      </div>
    </div>
  </section>
</template>
