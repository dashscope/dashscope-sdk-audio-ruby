# 百炼（DashScope）语音 SDK · Ruby 接入说明

**文档版本 1.2.0** ｜ 发布日期 2026-11-24

面向在 Ruby 服务端集成百炼语音能力的开发者。要求 Ruby ≥ 3.0，零第三方依赖（仅标准库）。
能力与 C#/PHP 版一一对应，真机验证清单用 `ruby bin/dashscope models` 现取。

## 配置 API Key 与访问地址

```bash
export DASHSCOPE_API_KEY=sk-xxxxxxxx
```

| 协议 | 地址 | 用途 |
| --- | --- | --- |
| `wss://dashscope.aliyuncs.com/api-ws/v1/inference` | 任务协议 | 实时识别 / 两路合成 |
| `wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=…` | 会话事件协议 | 实时对话 / 实时翻译 / Live 全双工 |
| `https://dashscope.aliyuncs.com/api/v1/services/audio/asr/transcription` | 异步两段式 | 录音文件转写 |
| `https://dashscope.aliyuncs.com/api/v1/services/aigc/multimodal-generation/generation` | 单次同步/SSE | 录音文件转写（Flash） |

**重要** 华北2（北京）建议业务空间专属域名（`{WorkspaceId}.cn-beijing.maas.aliyuncs.com`，替换 `url:` 即可）；
Sambert 仅支持北京地域。macOS Homebrew Ruby 缺系统信任库时 SDK 自动挂载常见 CA bundle，
也可用 `SSL_CERT_FILE` 显式指定。

## 功能使用

### 实时语音识别

```ruby
asr = DashScope::Speech::FunAsrSpeechTranscriber.new(model: 'qwen-audio-3.1-asr-flash-streaming')
asr.on_sentence_end = ->(s, _) { puts s.text }
sentences = asr.transcribe_pcm_file('speech_16k.pcm')   # 16k 单声道 16bit，20ms/帧节奏
```

### 流式语音合成

```ruby
tts = DashScope::Speech::CosyVoiceSpeechSynthesizer.new(
  model: 'qwen-audio-3.1-tts-flash', voice: 'longanfengyue_v3.1',   # 音色必须与模型同代际
  format: 'wav', sample_rate: 16_000)
File.binwrite('out.wav', tts.synthesize(['今天天气不错。']))
puts "计费：#{tts.usage_text}" if tts.usage_text    # qwen-audio 线如「字符 13，token 7+16=23」
```

### Sambert 语音合成

```ruby
smb = DashScope::Speech::SambertSpeechSynthesizer.new(
  model: 'sambert-zhijia-v1', format: 'mp3', sample_rate: 48_000)   # 发音人 = 模型名，无 voice 参数
File.binwrite('out.mp3', smb.synthesize('白日依山尽，黄河入海流。'))
```

### 录音文件转写（异步两段式）

```ruby
req = DashScope::Transcription::FileTranscriber::Request.new(
  model: 'fun-asr', file_urls: ['https://example.com/a.wav'], diarization_enabled: true)
client = DashScope::Transcription::FileTranscriber.new
client.transcribe(req) do |r|                      # 块参数为每次轮询的任务状态
  puts r.task_status
end.tap { }
outputs = client.transcribe(req)                   # 提交 → 轮询 → 下载全部成功子任务
outputs.each { |o| puts o.file.text }
```

### 录音文件转写（Flash）

```ruby
freq = DashScope::Transcription::FlashFileTranscriber::Request.new(
  audio: 'a.pcm', format: 'pcm', sample_rate: 16_000)   # 本地文件自动转 Data URI
puts DashScope::Transcription::FlashFileTranscriber.new.transcribe(freq).text
```

### 实时语音对话

```ruby
chat = DashScope::Qwen::Conversation.new(model: 'qwen-audio-3.1-realtime-plus',
                                         voice: 'longanfengyue_v3.1')
done = false
chat.on_user_transcript_completed = ->(t, _) { puts "[我] #{t}" }
chat.on_assistant_audio_chunk = ->(pcm) { io.write(pcm) }
chat.on_response_completed = ->(s) { done = true }
chat.connect
File.binread('ask16k.pcm').scan(/.{1,640}/m) { |f| chat.append_audio(f); chat.pump(0.02) }
8.times { chat.append_audio("\0" * 6400); chat.pump(0.2) }   # 补静音让服务端 VAD 判尾
chat.pump_until(45) { done }
chat.finish
```

### 全双工语音会话（Live）

```ruby
live = DashScope::Qwen::Live.new(           # qwen-audio-3.1-live 专用方言
  front_model: 'qwen-audio-4.0-realtime-preview', voice: 'yunshu',
  delegation: :client)                      # :none 实测模型不开口；:responses 需 responses_model:
live.on_assistant_text_delta = ->(t, _, _) { print t }
buf = +''
live.on_assistant_audio_chunk = ->(pcm, _, _) { buf << pcm }
live.connect
File.binread('ask16k.pcm').scan(/.{1,1280}/m) { |f| live.append_audio(f); live.pump(0.04) }
25.times { live.append_audio("\0" * 1280); live.pump(0.04) }   # 补 ~1s 静音帮助判尾
t = Time.now
live.pump(0.1) while Time.now - t < 30      # duplex 回复流式返回，等字幕/音频收完再收尾
live.finish                                  # session.close → session.closed（最终计费秒数）
puts "计费 #{live.usage.seconds}s（按会话秒，最少 3s）"
```

### 实时翻译

```ruby
tr = DashScope::Qwen::Translator.new(source_language: 'zh', target_language: 'en')
tr.on_translation_completed = ->(t, _) { puts t }
tr.connect
File.binread('ask16k.pcm').scan(/.{1,640}/m) { |f| tr.append_audio(f); tr.pump(0.02) }
tr.finish   # finish 会冲出最后一段，无需补静音
```

**计费口径** `qwen-audio-*-tts-*`（3.0/3.1 线）按 **token** 计费：task-finished 回执 usage 含
`input_tokens / output_tokens / total_tokens`（附带 `characters`）；`cosyvoice-*` 与 Sambert 按字符计费，只有 `characters`。
合成完成后从 `tts.usage`（Hash 原文）与 `tts.usage_text`（如「字符 26，token 14+32=46」）读取。

## 错误处理

统一抛 `DashScope::Error`（`code` 为 240xxx，见下表；`server_error_code / server_error_message / task_id / request_id` 用于排障）：

| Code | 含义 | Code | 含义 |
| --- | --- | --- | --- |
| 240001 | 配置无效 | 240073 | HTTP 响应体为空 |
| 240002 | 参数非法 | 240074 | HTTP 响应非法 |
| 240014 | 状态不允许该调用 | 240075 | 服务端返回错误（HTTP 面） |
| 240062 | 网络错误 | 240080 | 百炼服务端错误（task-failed / error 事件） |
| 240069 | Socket 被关闭 | 240091 | 连接超时 |
| 240070 | 鉴权失败 | 240092 | 等待 task-started / session.created 超时 |
| 240072 | HTTP 发送失败 | 240093 | 等待 task-finished / session.finished 超时 |

## 使用限制

- 上行音频单声道 16 bit PCM，16 kHz（电话场景 8 kHz + 带 `8k` 的模型，声明值必须与真实音频一致）。
- **连接生命周期**：一连接一任务。`stop()` 收到 `task-finished` 后 SDK 自动关闭并回收 socket，常驻服务无需手动 `dispose`；
  `stop()` 超时（服务端可能仍在补发）则保留连接可再次 `stop()` 续收；`cancel_keep_connection` 按语义保连接。
- 对话/翻译收尾按模型族自动分流，`finish_mode:` 可覆盖；请在**本轮应答结束后**再收尾。
- 下载转写结果（预签名 URL）时 SDK 刻意不发 `Authorization`、GET 不带 `Content-Type`——OSS 签名 v1
  把 Content-Type 计入签名串，多带会 `SignatureDoesNotMatch`。
- 本 SDK 不含本地编解码与端侧唤醒/VAD/AEC；只实现百炼（DashScope）协议。

## 版本

- 1.2.0：新增 **Qwen-Audio-Live 全双工语音会话**（`qwen-audio-3.1-live`，`DashScope::Qwen::Live`）：
  第三套事件方言（`session.input_audio.append` / `session.close`），前台模型 + 任务委派（client/responses），
  按会话秒计费。真机闭环：TTS 问句 → Live 语音回答 → ASR 复核一致。
- 1.1.1：合成计费口径修正——qwen-audio-*-tts-* 按 token 计费，SDK 透出 task-finished 的 usage
  （`usage` / `usage_text`；C# 对应 `Usage` / `SynthesisUsage`）。
- 1.1.0：首个 Ruby 版本，能力面对齐 C# / PHP 版 1.1.0（7 项能力，含 Sambert 单发方言）。
- gem 名 `dashscope`；命名空间 `DashScope`。
