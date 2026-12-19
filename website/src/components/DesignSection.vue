<script setup>
import IconBase from './IconBase.vue'
import { DEVICES } from '../data/devices.js'

const miniDevices = ['nas', 'phone', 'win'].map((id) => DEVICES.find((device) => device.id === id))
const swatches = [
  { name: '墨黑', hex: '#000000' },
  { name: 'YOPU 绿', hex: '#00D26A' },
  { name: '信号白', hex: '#FFFFFF' },
  { name: '暖纸', hex: '#F2F0E8' },
]
</script>

<template>
  <section id="design" class="section design">
    <div class="design__glow" aria-hidden="true"></div>
    <div class="container">
      <div class="section-head section-head--dark">
        <span class="section-head__index"><i aria-hidden="true"></i>03 / 设计语言</span>
        <span class="section-head__kicker mono">QUIET BY DEFAULT</span>
      </div>

      <div class="design__intro">
        <h2 class="display display--dark">好的连接界面，<br />应该安静得<em>像不存在</em>。</h2>
        <p class="design__lead">参照官方桌面版的克制，界面只留三件事：一个连接开关、一份设备列表、点开才出现的设备细节。其余能力跟随上游，不把没有的做成入口，也不让状态藏在二级菜单。</p>
      </div>

      <div class="design__grid">
        <article class="note-card note-card--connect">
          <div class="connect-visual" aria-hidden="true">
            <div class="connect-visual__top"><span class="mono">CONNECTION</span><span class="mono">STATE / 01</span></div>
            <div class="connect-visual__main">
              <span class="big-switch"><span class="big-switch__thumb"></span></span>
              <div class="connect-visual__text"><strong>已连接</strong><span>私人网络正在工作</span></div>
            </div>
            <div class="state-pills">
              <span class="state-pill is-active"><i></i>已连接</span>
              <span class="state-pill"><i></i>连接中…</span>
              <span class="state-pill"><i></i>未连接</span>
            </div>
          </div>
          <div class="note-card__copy">
            <span class="note-card__index mono">01 / 连接</span>
            <h3>连接，只占一个开关。</h3>
            <p>开关常驻顶部，状态永远是一句直白的话。已连接、连接中、未连接都有清楚的反馈；自动重连与后台保活在背后工作。</p>
          </div>
        </article>

        <article class="note-card note-card--device">
          <div class="device-visual" aria-hidden="true">
            <div v-for="device in miniDevices" :key="device.id" class="mini-row" :class="{ 'is-selected': device.id === 'nas', 'is-offline': !device.online }">
              <span class="mini-icon"><IconBase :name="device.icon" /></span>
              <div class="mini-info"><strong>{{ device.name }}</strong><span class="mono">{{ device.ip }}</span></div>
              <div class="mini-meta"><span class="mini-status"><i></i>{{ device.online ? '在线' : '离线' }}</span><span class="mono">{{ device.online ? `${device.latency} ms` : '—' }}</span></div>
            </div>
            <div class="mini-legend"><span><i class="lg-dot"></i>在线状态</span><span><i class="lg-ip">100.x</i>tailnet 地址</span><span><i class="lg-ms">ms</i>延迟</span></div>
          </div>
          <div class="note-card__copy">
            <span class="note-card__index mono">02 / 设备</span>
            <h3>设备，一眼读懂。</h3>
            <p>在线状态、100.x 地址与延迟，都落在同一行视线里。点开某台设备，才看到复制 IP、密钥过期这些细节；没有侧栏，也没有二级导航。</p>
          </div>
        </article>

        <article class="note-card note-card--exit">
          <div class="note-card__copy">
            <span class="note-card__index mono">03 / 克制</span>
            <h3>没有的，不假装有。</h3>
            <p>第一版不做 Exit Node、MagicDNS、Taildrop，也不放占位入口。它们仍在官方 tailscale-rs 的待办里；上游补齐后，我们再以薄适配接上，或把通用改进提 PR 回去。</p>
          </div>
          <div class="exit-visual" aria-hidden="true">
            <div class="exit-box">
              <span class="exit-box__icon"><IconBase name="exit" /></span>
              <span class="exit-box__kicker mono">EXIT NODE · NOT IN V1</span>
              <strong>这一版，先把设备连好。</strong>
              <span class="exit-box__tag">暂未支持 · 跟随上游</span>
            </div>
          </div>
        </article>
      </div>

      <div class="palette-strip">
        <div class="palette-strip__intro">
          <span class="mono">COLOR DNA</span>
          <p>颜色与气质取自定版图标：墨黑打底，YOPU 绿只用来标记信号与连接，暖纸留给需要慢慢读的文字。</p>
        </div>
        <ul class="swatches" aria-label="品牌色板">
          <li v-for="swatch in swatches" :key="swatch.hex"><span class="swatch" :style="{ '--swatch': swatch.hex }" aria-hidden="true"></span><div><strong>{{ swatch.name }}</strong><code>{{ swatch.hex }}</code></div></li>
        </ul>
      </div>
    </div>
  </section>
</template>
