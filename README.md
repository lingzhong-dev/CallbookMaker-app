# CallbookMaker

![CallbookMaker 应用界面预览](./docs/images/app-preview.jpg)

基于 Flutter 开发的 Live 应援 Call 本制作工具，支持 **Windows** 与 **Android**。

## 核心功能

- **音源与歌词获取**：支持导入本地音频 / LRC，或直连搜索 **网易云音乐**、**QQ 音乐** 的音源、歌词与译文（可按[《网关与 Cookie 配置教程》](./docs/gateway-config.md)配置 Cookie 获取 VIP 及已购数字专辑音源）。
- **时间轴编辑与打标**：内置常用 Call 法预设，支持自定义标签、对位 Call（含罗马音）、Mix / 口上备注、GT 警报，以及前 / 间 / 尾奏识别、段落拆分与歌词校时。
- **离线日语注音**：内置离线日语词典，自动生成汉字假名注音（Ruby）与罗马音，支持假名、罗马音、中文译文分层开关与导出。
- **节拍器与演练模式**：内置低延迟节拍器与全屏跟拍演练，支持倍速播放、BPM 自动获取 / 波形测算 / 手动测速、首拍对齐与音频延迟补偿。
- **多格式导出**：支持导出 PNG 长图、Excel（`.xlsx`）、纯文本与 JSON 工程文件，可附加完整的歌曲创作者与应援色信息。
- **主题与本地存档**：支持深浅色模式、应援色预设与自定义调色盘，提供多工程本地存档管理。

## 下载与安装

前往 [Releases](https://github.com/lingzhong-dev/CallbookMaker-app/releases) 下载对应平台安装包：

- **Windows**：安装程序（`setup.exe`）或便携压缩包（运行 `CallbookMaker.exe`）。
- **Android**：下载 `arm64-v8a` 或 `universal` 版本的 `.apk`。
- **应用内更新**：后续可在「更多 -> 关于 -> 检查更新」中一键更新。

## 从源码构建

环境要求：Flutter SDK（Dart >= 3.10.0）及对应平台编译工具链。

```bash
flutter pub get
flutter test
flutter build windows --release
flutter build apk --release
```

## 问题反馈

如果在使用过程中遇到问题或有功能建议，欢迎提交 [GitHub Issue](https://github.com/lingzhong-dev/CallbookMaker-app/issues) 或发邮件至 [lingzhongmiao@gmail.com](mailto:lingzhongmiao@gmail.com)。

## 致谢

- UI 设计参考与灵感来自 [FlClash](https://github.com/chen08209/FlClash)，非常感谢该项目在界面与交互上的优秀实现。
- 感谢以下朋友在开发过程中的协助测试与反馈：
  - 洛雪绫波
  - 空想主义者
  - 俗书
  - PriorityLeft
  - cmy

## 支持作者

如果觉得本项目对你有帮助，欢迎点一个 [Star](https://github.com/lingzhong-dev/CallbookMaker-app) 或赞赏支持：

<img src="./docs/images/wechat-reward.jpg" alt="微信赞赏码" width="260" />

## 寄语

> それぞれが好きなことで頑張れるなら  
> 如果每个人都能为自己的所爱付诸努力  
> 新しい場所がゴールだね  
> 终点就会是全新的舞台  
> ——《僕らは今のなかで》(我们活在当下) - μ's

## 开源协议

[GNU General Public License v3.0](./LICENSE)

---

Made with ❤ by 澪终
