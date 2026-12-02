# DashScope 语音 SDK · Ruby 版

[![License](https://img.shields.io/badge/license-Apache%202.0-blue.svg)](LICENSE)

[English](README.md) | 中文

阿里云百炼（DashScope）语音能力的 Ruby 实现。架构与官方 C# / PHP 版 SDK 对齐：
**零第三方依赖**（仅 Ruby 标准库：socket / openssl / net-http / json），
同步阻塞 + 回调模型，同一套 240xxx 错误码与模型族路由规则，同批真机验证事实。

> 完整上手指南见 [usage.md](usage.md)（中文）。

## 能力矩阵

| 能力 | 类 | 通信方式 |
| --- | --- | --- |
| 实时语音识别 | `DashScope::Speech::FunAsrSpeechTranscriber` | WebSocket 全双工·任务协议 |
| 流式语音合成 | `DashScope::Speech::CosyVoiceSpeechSynthesizer` | WebSocket 全双工·任务协议 |
| Sambert 语音合成 | `DashScope::Speech::SambertSpeechSynthesizer` | WebSocket·任务协议（单发式） |
| 录音文件转写（异步） | `DashScope::Transcription::FileTranscriber` | HTTPS 提交 + 轮询 |
| 录音文件转写（Flash） | `DashScope::Transcription::FlashFileTranscriber` | HTTPS 单次调用（可 SSE） |
| 实时语音对话 | `DashScope::Qwen::Conversation` | WebSocket·会话事件协议 |
| 全双工语音会话（Live） | `DashScope::Qwen::Live` | WebSocket·Live 事件方言 |
| 实时翻译 | `DashScope::Qwen::Translator` | WebSocket·会话事件协议 |

模型可用集与默认值以 `ruby bin/dashscope models` 现取为准（★=默认，✗=已知不可用）。

## 安装与要求

Ruby ≥ 3.0（macOS 上 Homebrew Ruby 不带系统信任库时，SDK 会自动挂载常见 CA bundle，
也可用环境变量 `SSL_CERT_FILE` 显式指定）。

```ruby
require 'dashscope'   # gem install dashscope 后；仓库内直接 require_relative 'lib/dashscope'
```

API Key：`export DASHSCOPE_API_KEY=sk-xxx`（在[百炼控制台](https://bailian.console.aliyun.com/)获取），
或各构造器的 `api_key:`。

## 快速上手

```ruby
require 'dashscope'

# Sambert 单发合成（发音人 = 模型名，无 voice 参数；仅北京地域）
wav = DashScope::Speech::SambertSpeechSynthesizer.new(
  model: 'sambert-zhichu-v1', format: 'wav', sample_rate: 48_000
).synthesize('白日依山尽，黄河入海流。')
File.binwrite('out.wav', wav)

# 流式合成：边收边播
tts = DashScope::Speech::CosyVoiceSpeechSynthesizer.new(
  model: 'qwen-audio-3.1-tts-flash', voice: 'longanfengyue_v3.1', format: 'pcm')
tts.stream_audio(['今天天气不错。', '适合出门走走。']) { |chunk| player.feed(chunk) }

# 实时识别
asr = DashScope::Speech::FunAsrSpeechTranscriber.new
asr.on_sentence_end = ->(s, _) { puts "[定稿] #{s.text}" }
sentences = asr.transcribe_pcm_file('speech_16k.pcm')

# 录音文件转写（异步两段式）
req = DashScope::Transcription::FileTranscriber::Request.new(
  model: 'fun-asr', file_urls: ['https://example.com/a.wav'])
DashScope::Transcription::FileTranscriber.new.transcribe(req) do |r|
  puts r[:file].text rescue nil
end
```

对话/翻译等长连接能力用回调 + 事件泵（`pump` / `pump_until`）驱动，完整可运行示例见 `bin/dashscope`。

## 示例 CLI

```bash
export DASHSCOPE_API_KEY=sk-xxx
ruby bin/dashscope sambert --text "白日依山尽。" --sample-rate 48000 --output s.wav
ruby bin/dashscope tts     --text "今天天气不错。" --output t.pcm --sample-rate 16000 --format pcm
ruby bin/dashscope asr     --audio t.pcm
ruby bin/dashscope flash   --audio t.pcm --format pcm --sample-rate 16000
ruby bin/dashscope filetrans --model fun-asr --file-url https://example.com/a.wav
ruby bin/dashscope chat    --audio ask16k.pcm            # 自动补音色与 1.6s 判尾静音
ruby bin/dashscope translate --audio ask16k.pcm --source zh --target en
ruby bin/dashscope models [--face …] [--names-only]
```

## 与 C#/PHP 版的行为对齐要点

- 错误码 240001–240093 同段语义；`DashScope::Error` 携带 `server_error_code / server_error_message / task_id / request_id`。
- **Sambert 单发方言**：`streaming="out"`、文本随 run-task 的 `payload.input.text` 一次交完、无 continue/finish、
  无 voice 参数；`tts` 命令传入 `sambert-*` 会被本地拦截并指路。
- **合成计费分口径**：`qwen-audio-*-tts-*` 按 token 计费（task-finished 的 usage 含 `input_tokens/output_tokens/total_tokens`），`cosyvoice-*` 与 Sambert 按字符计费。收尾后经 `usage` / `usage_text` 透出（`CosyVoiceSpeechSynthesizer.format_usage` 为纯函数）。
- **Realtime 收尾三态**：`qwen-audio-*-realtime` 发 `session.finish` 即断；omni 系只关连接；其余等 `session.finished`；按模型名自动判定，`finish_mode:` 可覆盖。
- **任务协议连接回收**：一连接一任务。`stop()`/`wait_finished` 收到 `task-finished` 后自动关连接回收 fd（服务端不会主动断）；
  纯超时保留连接可再次 `stop()` 续收；`cancel_keep_connection` 保连接；异常路径由 `dispose` 兜底。
- **传输安全**：WSS 校验证书链，并在本地 OpenSSL 支持时强制主机名校验（`verify_hostname`，Ruby ≥ 3.2 标配）；
  `url:` 护栏按主机名白名单（`dashscope[-intl].aliyuncs.com` / `*.maas.aliyuncs.com`），路径含域名的构造 URL 一律拒绝。
- **Live 第三方言**（`qwen-audio-3.1-live`，`Qwen::Live`）：同为 `/api-ws/v1/realtime` 端点但事件词汇完全不同——
  `session.input_audio.append` 上行、`session.close`→`session.closed` 收尾；`session.update` 必带前台模型
  （4.0-preview+duplex 或 3.1-flash+server_vad）与 `delegation`（none 实测不开口）；音色跟前台模型走；按会话秒计费（最少 3s）。
  与对话面名字互斥，SDK 本地双向拦截。
- **对话面送完音频必须补 ≥ silence_duration_ms 的静音**（CLI 补 1.6s），并等 `response.done` 再收尾。
- **qwen-audio realtime 必须给音色**（实测不给会被服务端判 `The specified voice does not exist`），CLI 按模型线自动补 `longanfengyue_v3.1`。
- **下载 transcription_url 不带 Authorization、GET 不带 Content-Type**：OSS 预签名 v1 把 Content-Type 计入签名串，多带这一个头就是 `SignatureDoesNotMatch`。

## 测试

```bash
ruby test/run.rb   # 离线自检：payload 组包 / 命名规则 / 帧编解码 / 本地拦截（不联网、不需要 Key）
```

## 目录结构

```
lib/dashscope.rb                 装载入口
lib/dashscope/support.rb         错误码 / 异常 / 鉴权 / 模型族路由
lib/dashscope/websocket.rb       RFC6455 纯 Ruby 客户端（握手、掩码、分片、ping/pong、CA 兜底）
lib/dashscope/task_protocol.rb   run-task / continue-task / finish-task 状态机（duplex 与 out 两种方言）
lib/dashscope/qwen_channel.rb    OpenAI Realtime 风格事件通道（收尾三态）
lib/dashscope/http.rb            百炼网关 HTTPS + SSE（Net::HTTP）
lib/dashscope/speech/            识别 / 两路合成
lib/dashscope/qwen/              对话 / 翻译 / Live 全双工
lib/dashscope/transcription/     异步两段式 / Flash
bin/dashscope                    示例 CLI（8 能力 + models 真机验证清单）
test/run.rb                      离线自检
```

## License

Apache License 2.0 — 详见 [LICENSE](LICENSE) 与 [NOTICE](NOTICE)。
