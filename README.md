<div align="center">

<a href="https://github.com/hesitation-snow/Yomiru/releases/latest" title="Yomiru — 轻之国度第三方阅读客户端">
  <img src="assets/readme/hero.svg" alt="Yomiru — 轻之国度第三方阅读客户端" width="100%">
</a>

<br>

[![GitHub Stars](https://img.shields.io/github/stars/hesitation-snow/Yomiru?style=for-the-badge&logo=github&color=8b6eff)](https://github.com/hesitation-snow/Yomiru/stargazers)
[![GitHub Release](https://img.shields.io/github/v/release/hesitation-snow/Yomiru?style=for-the-badge&logo=githubactions&color=e05895)](https://github.com/hesitation-snow/Yomiru/releases/latest)
[![License](https://img.shields.io/github/license/hesitation-snow/Yomiru?style=for-the-badge&color=60a5fa)](./LICENSE)
[![Platforms](https://img.shields.io/badge/Android%20%7C%20iOS-Flutter%203-10b981?style=for-the-badge&logo=flutter&logoColor=white)](https://github.com/hesitation-snow/Yomiru/releases/latest)

**Yomiru** 是一款基于 Flutter 打造的轻之国度第三方阅读客户端，支持小说阅读、双端听书与社区浏览。

</div>

> [!NOTE]
> Yomiru 是非官方第三方客户端，仅用于学习与测试。作品与社区数据均来自轻之国度服务；不提供任何绕过访问控制、付费机制或站点限制的功能。

## ✦ 主要功能

<table>
<tr>
<td width="50%" valign="top">
<p><b>📖 阅读体验</b></p>
<p>支持滚动与翻页双模式阅读，提供简繁体切换、排版调节、插画混排与多种阅读配色。</p>
</td>
<td width="50%" valign="top">
<p><b>👤 个人中心</b></p>
<p>统一管理书架、阅读历史、消息通知、任务中心与勋章展示，常用功能一目了然。</p>
</td>
</tr>
<tr>
<td width="50%" valign="top">
<p><b>🎧 有声听书</b></p>
<p>支持 Android 与 iOS 双端朗读、在线神经网络语音及自定义 TTS，随时用声音陪伴阅读。</p>
</td>
<td width="50%" valign="top">
<p><b>💬 社区与互动</b></p>
<p>浏览推荐频道、榜单与动态话题，支持查看书评、访问用户主页及参与社区互动。</p>
</td>
</tr>
</table>

## ✦ 下载

前往 [GitHub Releases](https://github.com/hesitation-snow/Yomiru/releases/latest) 获取最新版本的 Android（`.apk`）与 iOS（`.ipa`）安装包。

<details>
<summary><b>从源码构建（Flutter 3.47.0 / Dart &gt;=3.12.0）</b></summary>

```bash
git clone https://github.com/hesitation-snow/Yomiru.git
cd Yomiru
flutter pub get
flutter build apk --release
# iOS（仅 macOS）: flutter build ios --release --no-codesign
```

</details>

## ✦ 说明与反馈

- **数据与隐私**：作品与账号数据来自轻之国度服务；登录会话凭据通过 `flutter_secure_storage` 保存，阅读偏好与缓存保存在本机私有目录。
- **问题反馈**：连接异常请先在浏览器确认轻之国度官网能否正常访问；反馈与交流可在应用内 **设置 → 反馈问题**、[GitHub Issues](https://github.com/hesitation-snow/Yomiru/issues) 或 [Telegram 讨论群组](https://t.me/FurippuFurappazu) 联系。
- **开源协议**：代码采用 [MIT License](./LICENSE)；第三方依赖、轻之国度站点内容及相关资源分别适用各自许可。

<br>

<div align="center">
  <a href="https://github.com/hesitation-snow/Yomiru/releases/latest">
    <img src="assets/readme/cta.svg" alt="终章 · 翻开下一章" width="100%">
  </a>
</div>
