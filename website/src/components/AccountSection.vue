<script setup>
import IconBase from './IconBase.vue'
</script>

<template>
  <section id="account" class="section account">
    <div class="account__glow" aria-hidden="true"></div>
    <div class="container">
      <div class="section-head section-head--dark">
        <span class="section-head__index"><i aria-hidden="true"></i>01 / 登录与归属</span>
        <span class="section-head__kicker mono">YOUR TAILSCALE IDENTITY · YOUR TAILNET</span>
      </div>

      <div class="account__intro">
        <h2 class="display display--dark">登录已有的 <em>tailnet</em>，<br />不是注册新账号。</h2>
        <div class="account__lead">
          <p>YMesh 是<strong>兼容 Tailscale 网络的鸿蒙客户端</strong>，不是另一套组网服务。它没有独立的 YOPU 账号体系，只使用 Tailscale 网络里的身份凭证，把当前设备加入你已有的 tailnet。</p>
        </div>
      </div>

      <div class="account__grid">
        <div class="account-flow">
          <div class="account-flow__head">
            <span class="mono">登录归属 / IDENTITY FLOW</span>
            <span class="account-flow__badge">不经过 YOPU 服务器</span>
          </div>
          <ol class="flow-steps" aria-label="登录归属流程示意">
            <li class="flow-step">
              <span class="flow-step__icon"><IconBase name="devices" /></span>
              <div class="flow-step__body">
                <span class="mono">01 · 你的设备</span>
                <strong>这台鸿蒙设备上的 YMesh</strong>
                <p>提供原生界面，发起登录与连接。</p>
              </div>
            </li>
            <li class="flow-connector" aria-hidden="true"><span></span></li>
            <li class="flow-step">
              <span class="flow-step__icon"><IconBase name="key" /></span>
              <div class="flow-step__body">
                <span class="mono">02 · 身份凭证</span>
                <strong>Tailscale 账号授权，或 auth key</strong>
                <p>只证明「你有权加入这张网」，不是 YOPU 账号。</p>
              </div>
            </li>
            <li class="flow-connector" aria-hidden="true"><span></span></li>
            <li class="flow-step flow-step--target">
              <span class="flow-step__icon"><IconBase name="network" /></span>
              <div class="flow-step__body">
                <span class="mono">03 · 你已有的网络</span>
                <strong>你的 Tailscale tailnet</strong>
                <p>设备、成员、权限与密钥都由 Tailscale 管理；YMesh 不运营协调服务器。</p>
              </div>
            </li>
          </ol>
          <p class="account-flow__foot"><IconBase name="info" /><span>没有 YOPU 账号这一环，也没有 YMesh 自建的协调服务器。</span></p>
        </div>

        <div class="account__methods">
          <article class="auth-card">
            <div class="auth-card__top">
              <span class="auth-card__icon"><IconBase name="browser" /></span>
              <div><span class="auth-card__tag mono">方式 A · 已有账号</span><h3>浏览器授权</h3></div>
            </div>
            <p class="auth-card__text">点击登录后，YMesh 会打开 <strong>Tailscale 官方授权页面</strong>。你在官方页面用已有的 Tailscale 账号确认，这台设备才加入你的 tailnet。密码只进官方页面，不经过 YMesh。</p>
            <p class="auth-card__foot"><IconBase name="shield" /><span>官方标准流程 · 需要已有的 Tailscale 账号</span></p>
          </article>

          <article class="auth-card">
            <div class="auth-card__top">
              <span class="auth-card__icon"><IconBase name="key" /></span>
              <div><span class="auth-card__tag mono">方式 B · 管理员创建</span><h3>auth key 预授权</h3></div>
            </div>
            <p class="auth-card__text">由 tailnet 管理员（也可以是你自己）在 <strong>Tailscale 管理台</strong>创建一个 auth key，再填入 YMesh。设备凭这把预授权钥匙加入对应的 tailnet，不要求当场登录账号；适合无人值守的备用机或批量加入。</p>
            <p class="auth-card__foot"><IconBase name="key" /><span>管理员创建的凭证 · 加入的仍是已有 tailnet</span></p>
          </article>
        </div>
      </div>

      <div class="ownership-strip">
        <div class="ownership-item">
          <IconBase name="user" />
          <div><strong>没有独立 YOPU 账号</strong><span>不需要在 YMesh 注册，也不多记一套密码。</span></div>
        </div>
        <div class="ownership-item">
          <IconBase name="server" />
          <div><strong>不自建协调服务器</strong><span>第一版不运营、不连接 YOPU 控制面，也不能脱离 Tailscale 单独组网。</span></div>
        </div>
        <div class="ownership-item">
          <IconBase name="shield" />
          <div><strong>身份与权限仍归 Tailscale</strong><span>能加入哪张网、看到哪些设备，由你的 tailnet 决定。</span></div>
        </div>
      </div>
    </div>
  </section>
</template>
