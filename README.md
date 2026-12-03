<div align="center">

<a href="https://github.com/hesitation-snow/Yomiru/releases/latest" title="Yomiru — 掌中轻小说文库">
  <img src="assets/readme/hero.svg" alt="Yomiru — 把轻之国度装进你的口袋" width="100%">
</a>

<br>

[![GitHub Stars](https://img.shields.io/github/stars/hesitation-snow/Yomiru?style=for-the-badge&logo=github&color=8b6eff)](https://github.com/hesitation-snow/Yomiru/stargazers)
[![GitHub Release](https://img.shields.io/github/v/release/hesitation-snow/Yomiru?style=for-the-badge&logo=githubactions&color=e05895)](https://github.com/hesitation-snow/Yomiru/releases/latest)
[![License](https://img.shields.io/github/license/hesitation-snow/Yomiru?style=for-the-badge&color=60a5fa)](./LICENSE)
[![Platforms](https://img.shields.io/badge/Android%20%7C%20iOS-Flutter%203-10b981?style=for-the-badge&logo=flutter&logoColor=white)](https://github.com/hesitation-snow/Yomiru/releases/latest)

**「 把轻之国度装进你的口袋 」** —— 基于 Flutter 打造的轻之国度第三方阅读器，支持小说阅读、双端听书、离线缓存与社区交流。

</div>

> [!NOTE]
> Yomiru 是非官方第三方客户端，仅用于学习与测试。作品与社区数据均来自轻之国度服务；不提供任何绕过访问控制、付费机制或站点限制的功能。

## ✦ 核心特性

<table>
<tr>
<td width="50%" valign="top">

#### 📖 文库质感阅读器
滚动 / 翻页双模式，支持首行缩进、两端对齐、正文加粗、字号行距与十六进制自定义配色，支持简体 / 繁体实时转换及音量键翻页。

#### 🎧 双端有声听书
覆盖 Android 与 iOS 原生语音、Edge 神经网络语音及自定义 TTS 配置；退出阅读器后仍可后台持续朗读、自动连播下一章并支持锁屏控制。

#### 💬 轻国社区与动态
首页频道与榜单浏览、官方话题标签筛选、图文动态与评论发布/删除、用户主页关注、私信聊天，以及任务中心与勋章展示。

</td>
<td width="50%" valign="top">

#### 📚 书架与离线 EPUB
云端书架同步、阅读历史续读与章节正文缓存；可将已取得权限的章节一键打包导出为带插画与目录的 EPUB 或 TXT。

#### 🖼️ 插画混排与赏图
正文插画全幅混排，支持多图画廊浏览、零死区双指捏合缩放、单指续滑回弹，以及一键保存原图到本地相册。

#### 🫧 Material 3 与液态玻璃
全站统一 Material 3 设计，支持浅色、深色与纯黑模式；基于 GLSL 着色器实现液态玻璃悬浮底栏与听书控制条，适配平板横竖屏。

</td>
</tr>
</table>

## ✦ 下载与安装

| 平台 | 产物说明 | 获取地址 |
| :--- | :--- | :--- |
| **Android** | `yomiru-android-universal-*.apk`（正式签名通用包，涵盖 `armeabi-v7a` / `arm64-v8a` / `x86_64`） | [GitHub Releases](https://github.com/hesitation-snow/Yomiru/releases/latest) |
| **iOS** | `yomiru-ios-*-unsigned.ipa`（未签名构建包，iOS 15.0+，需自签后安装） | [GitHub Releases](https://github.com/hesitation-snow/Yomiru/releases/latest) |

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

## ✦ 数据、反馈与许可

- **数据与隐私**：作品与账号数据来自轻之国度服务；登录会话凭据通过 `flutter_secure_storage` 保存，阅读偏好与章节/图片/音频缓存保存在本机私有目录。
- **问题反馈**：连接异常请先在浏览器确认轻之国度官网能否正常访问；反馈与交流可在应用内 **设置 → 反馈问题**、[GitHub Issues](https://github.com/hesitation-snow/Yomiru/issues) 或 [Telegram 讨论群组](https://t.me/FurippuFurappazu) 联系。
- **开源协议**：代码采用 [MIT License](./LICENSE)；第三方依赖、轻之国度站点内容及相关资源分别适用各自许可。

<br>

<div align="center">
  <a href="https://github.com/hesitation-snow/Yomiru/releases/latest">
    <img src="assets/readme/cta.svg" alt="终章 · 翻开下一章" width="100%">
  </a>
</div>
