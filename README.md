# VoiceTube

**OpenClose** 出品的轻量级原生 macOS 语音朗读与 YouTube 字幕转中文工具。专为键盘操作与 macOS 旁白（VoiceOver）体验深度优化。

A clean, VoiceOver-friendly native macOS text-to-speech player and YouTube transcript-to-Chinese converter by **OpenClose**.

- **出品 / Publisher**: OpenClose
- **作者 / Author**: Robert Lau
- **联系邮箱 / Email**: robert.liu656@gmail.com
- **开源协议 / License**: MIT

---

## 核心功能 / Features

1. **微软全语音库免费在线朗读**
   - 内置微软 Neural 语音库全部 **318 个自然语音**，覆盖 **142 种语言和地区**（默认中文普通话「云希」男声、1.5 倍速）。
   - 支持单次粘贴十万字以上长文，后台自动分段与提前缓冲，点播放一两秒即可开口。
   - 朗读时自动跳过 `http/https/www` 网址链接、Markdown 装饰符号、分隔线和 HTML 标签，不干扰正常听感。
2. **原生键盘与旁白（VoiceOver）友好**
   - 按 `Tab` / `Shift + Tab` 在所有按钮、下拉框与文本框之间顺次循环，绝不会在文本框里误插制表符。
   - 支持 macOS 原生媒体键全局控制（后台也能控场）：`F7` 快退约 1 分钟、`F8` 播放/暂停、`F9` 快进约 1 分钟。
   - 连按快进/快退自动防抖并立即取消旧任务，连按十次也能在 2 秒内直接从新落点开口朗读。
3. **一键导出 128 kbps MP3**
   - 按 `Command + E` 或点击「导出 MP3」，使用当前选中的语音与语速并行合成并编码为标准 128 kbps、44.1 kHz 的 MP3 文件。
4. **Convert：YouTube 链接一键转中文长文并自动载入朗读**
   - 在同一个文本框里粘贴 YouTube 视频或播客链接，点击「Convert」（或按 `Command + T`），自动提取完整字幕并翻译为简体中文 UTF-8 文稿，保存到 `~/Documents/VoiceTube/`，完成后自动载入文本框，直接按播放就能收听。

---

## 关于翻译 API Key 的特别说明 / Important Note on Translation API Key

- **免费朗读与 MP3 导出**：开箱即用，直接调用微软免费在线 Neural 语音接口，无需配置任何 API Key。
- **YouTube Convert 翻译功能**：**本仓库不包含任何个人 API Key（包括作者的千问 API Key）**。如果你希望使用 Convert 功能将 YouTube 字幕翻译成中文，请自行准备并配置你喜欢的翻译 API：
  - 推荐使用阿里云百炼千问翻译模型（如 `qwen-mt-plus`，支持 `flash` / `lite` 自动降级）；
  - 同时也兼容任意 **OpenAI API 格式** 的翻译或大模型接口（如 OpenAI、DeepSeek、Gemini 兼容接口、本地 Ollama 等）。

配置方法：复制仓库里的 `config.example.json` 到 `~/.config/voicetube/config.json`，填入你的密钥和接口地址即可：

```bash
mkdir -p ~/.config/voicetube
cp config.example.json ~/.config/voicetube/config.json
```

`~/.config/voicetube/config.json` 示例：

```json
{
  "api_base": "https://dashscope.aliyuncs.com/compatible-mode/v1",
  "api_key": "YOUR_API_KEY_HERE",
  "model": "qwen-mt-plus"
}
```

也可以通过环境变量 `VOICETUBE_API_KEY`（或 `DASHSCOPE_API_KEY` / `OPENAI_API_KEY`）提供密钥。配置文件与应用程序完全分离，不会随代码提交或覆盖。

---

## 安装与编译 / Installation

### 环境要求 / Requirements
- macOS 13 或更高版本（需已安装 Xcode Command Line Tools，即 `swiftc`）
- Python 3.10+
- `ffmpeg`（用于 128k MP3 导出，可通过 `brew install ffmpeg` 安装）

### 一键编译安装 / Build & Install

```bash
git clone https://github.com/robertliu656-source/VoiceTube.git
cd VoiceTube
chmod +x build.sh
./build.sh
open -a /Applications/VoiceTube.app
```

安装完成后，可以把 `/Applications/VoiceTube.app` 拖进 Dock 栏随时打开。

---

## 快捷键一览 / Keyboard Shortcuts

- `Command + 回车` 或 `Command + P`：播放 / 暂停
- `Command + .`：停止并回到开头
- `Command + [` / `Command + ]`：快退 / 快进约 1 分钟
- `Command + =` / `Command + -`：加快 / 减慢语速
- `Command + T`：Convert（将文本框中的 YouTube 链接转为中文文稿）
- `Command + E`：导出为 128k MP3
- `Command + Shift + K`：清空文本
- `Tab` / `Shift + Tab`：在所有控制按钮、下拉框与文本框间循环切换焦点
- `F7` / `F8` / `F9`：全局媒体键控制快退、播放/暂停、快进
