# CodaLyrics — Coda播放器歌词增强

为音乐 App **Coda**（Bundle ID `wow.caicai.coda`）注入的逐句歌词插件：在播放器 / 锁屏 / 灵动岛区域按句展示歌词，支持多来源检索、本地缓存与显示样式调整。设置页入口「歌词显示」。

- 纯 Objective-C 实现，**零 Swift 运行时、零内存扫描**。
- 适配 `lcsign` 重签名、`gnoix` 容器等非默认宿主环境：放宽宿主识别（资源包 / 可执行名 / 嵌套 .app 标识 / 已加载镜像），跨窗口递归补挂入口，并在回到前台时重扫；与其它插件并存时入口自动避让，不覆盖、不遮挡。
- 兼容 iOS 14 及以上。

## 功能

- **多来源歌词**：网易云音乐、QQ 音乐、LRCLIB、AMLL（TTML），可自动或手动指定来源。
- **本地缓存**：同一首歌离线复用，切换来源时自动清缓存重新检索。
- **显示样式**：歌手栏位（歌名歌手 / 歌名 / 歌手）、前奏期间显示（词曲名单 / 歌名 / 首句）、歌词时间偏移（±5 秒，步长 0.1 秒）。
- **诊断**：一键复制最近运行日志，便于排查取词与显示问题。
- **多插件避让**：保留其它插件已挂载的入口按钮，本插件入口排在其后；切换页面时只清理自己的入口，不影响他人。

## 下载

**Releases** 页面提供预编译真机 universal dylib（arm64 + arm64e）：附件 `CodaLyrics_1.22.dylib`。受 GitHub 附件名规则限制，附件名使用 ASCII；本地源码编译产物为 `Coda播放器歌词增强_1.22.dylib`，注入时以实际放置的文件名为准。仓库源码树内不内置二进制产物。

## 目录结构

```
coda-lyrics/
├── src/
│   └── thin.m            # 插件全部源码（单文件，纯 Objective-C）
├── build.sh              # 构建脚本（模拟器 / 真机）
├── inject_dylib.py       # 向 Mach-O 注入 LC_LOAD_DYLIB 的辅助脚本
├── LICENSE
└── README.md
```

## 构建

需要 Xcode 命令行工具（`xcrun` / clang）。

```bash
# 模拟器（arm64, iOS 16.0 起）
./build.sh sim

# 真机（arm64, iOS 16.0 起）
./build.sh dev
```

### 真机 universal（arm64 + arm64e，iOS 14.0 起）

```bash
xcrun --sdk iphoneos clang -arch arm64e -arch arm64 \
  -miphoneos-version-min=14.0 -O2 -fobjc-arc -fmodules \
  -dynamiclib \
  -install_name @executable_path/Frameworks/Coda播放器歌词增强_1.22.dylib \
  -isysroot $(xcrun --sdk iphoneos --show-sdk-path) \
  -framework Foundation -framework UIKit -framework MediaPlayer \
  src/thin.m -o build/troll/Coda播放器歌词增强_1.22.dylib

codesign -f -s - build/troll/Coda播放器歌词增强_1.22.dylib
```

## 注入

将编译产物放入 App 的 `Frameworks/` 目录后，向主二进制注入 `LC_LOAD_DYLIB`：

```bash
python3 inject_dylib.py <主二进制路径> @executable_path/Frameworks/Coda播放器歌词增强_1.22.dylib
```

随后重新签名 App 即可。

## 歌词来源说明

歌词来自上述公开歌词库，插件仅在本地显示，**不存储、不转传音频**；词曲版权归原作者及唱片公司所有。LRCLIB / AMLL 等公共库的条目以其自身授权为准。

## 免责声明

本项目仅供个人学习与研究使用，不保证歌词准确、完整或持续可用，使用风险自担。源码公开仅供学习交流。

## 仓库

https://github.com/GJY1026/coda-lyrics
