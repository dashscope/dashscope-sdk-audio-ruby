# DashScope Speech SDK for Ruby

[![License](https://img.shields.io/badge/license-Apache%202.0-blue.svg)](LICENSE)

English | [中文](README_zh.md)

Ruby implementation of the speech capabilities of Alibaba Cloud Model Studio
(DashScope). Architecture and artifacts are aligned with the official C# / PHP
SDKs: **zero third-party dependencies** (Ruby standard library only — socket /
openssl / net-http / json), synchronous blocking + callback model, the same
240xxx error-code contract and model-family routing rules, and the same set of
on-device verified facts.

## Capabilities

| Capability | Class | Transport |
| --- | --- | --- |
| Real-time speech recognition | `DashScope::Speech::FunAsrSpeechTranscriber` | WebSocket full-duplex, task protocol |
| Streaming text-to-speech | `DashScope::Speech::CosyVoiceSpeechSynthesizer` | WebSocket full-duplex, task protocol |
| Sambert TTS | `DashScope::Speech::SambertSpeechSynthesizer` | WebSocket, task protocol (one-shot dialect) |
| File transcription (async) | `DashScope::Transcription::FileTranscriber` | HTTPS submit + polling |
| File transcription (flash) | `DashScope::Transcription::FlashFileTranscriber` | HTTPS single call (optional SSE) |
| Real-time voice conversation | `DashScope::Qwen::Conversation` | WebSocket, session events |
| Full-duplex voice session (Live) | `DashScope::Qwen::Live` | WebSocket, Live event dialect |
| Real-time translation | `DashScope::Qwen::Translator` | WebSocket, session events |

The authoritative model availability list and defaults come straight from the
CLI: `ruby bin/dashscope models` (★ = default, ✗ = known unavailable).

## Requirements & installation

Ruby ≥ 3.0. On macOS, Homebrew Ruby often ships without the system trust
store; the SDK automatically loads common CA bundles, and `SSL_CERT_FILE` can
override explicitly.

```ruby
require 'dashscope'   # after `gem install dashscope`; in-repo: require_relative 'lib/dashscope'
```

API key: `export DASHSCOPE_API_KEY=sk-...` (create one in the
[Model Studio console](https://bailian.console.aliyun.com/)), or pass
`api_key:` to any constructor.

## Quick start

```ruby
require 'dashscope'

# Sambert one-shot synthesis (voice = model name, no voice param; Beijing region only)
wav = DashScope::Speech::SambertSpeechSynthesizer.new(
  model: 'sambert-zhichu-v1', format: 'wav', sample_rate: 48_000
).synthesize('白日依山尽，黄河入海流。')
File.binwrite('out.wav', wav)

# Streaming TTS: feed a player chunk by chunk
tts = DashScope::Speech::CosyVoiceSpeechSynthesizer.new(
  model: 'qwen-audio-3.1-tts-flash', voice: 'longanfengyue_v3.1', format: 'pcm')
tts.stream_audio(['今天天气不错。', '适合出门走走。']) { |chunk| player.feed(chunk) }

# Real-time recognition
asr = DashScope::Speech::FunAsrSpeechTranscriber.new
asr.on_sentence_end = ->(s, _) { puts "[final] #{s.text}" }
sentences = asr.transcribe_pcm_file('speech_16k.pcm')

# File transcription (async two-phase)
req = DashScope::Transcription::FileTranscriber::Request.new(
  model: 'fun-asr', file_urls: ['https://example.com/a.wav'])
DashScope::Transcription::FileTranscriber.new.transcribe(req) do |r|
  puts r[:file].text rescue nil
end
```

Long-lived session capabilities (conversation / translation / Live) are driven
by callbacks plus an event pump (`pump` / `pump_until`). See `bin/dashscope`
for complete runnable examples.

## Sample CLI

```bash
export DASHSCOPE_API_KEY=sk-xxx
ruby bin/dashscope sambert --text "白日依山尽。" --sample-rate 48000 --output s.wav
ruby bin/dashscope tts     --text "今天天气不错。" --output t.pcm --sample-rate 16000 --format pcm
ruby bin/dashscope asr     --audio t.pcm
ruby bin/dashscope flash   --audio t.pcm --format pcm --sample-rate 16000
ruby bin/dashscope filetrans --model fun-asr --file-url https://example.com/a.wav
ruby bin/dashscope chat    --audio ask16k.pcm            # auto voice + 1.6s trailing silence
ruby bin/dashscope translate --audio ask16k.pcm --source zh --target en
ruby bin/dashscope models [--face …] [--names-only]
```

## Behavior aligned with the C# / PHP SDKs

- Error codes 240001–240093 share the same semantics; `DashScope::Error`
  carries `server_error_code / server_error_message / task_id / request_id`.
- **Sambert one-shot dialect**: `streaming="out"`, the full text rides in the
  run-task `payload.input.text`, no continue/finish, no voice param. Passing
  `sambert-*` to the `tts` command is intercepted locally with guidance.
- **Split billing for synthesis**: `qwen-audio-*-tts-*` bills by tokens
  (task-finished usage carries `input_tokens/output_tokens/total_tokens`);
  `cosyvoice-*` and Sambert bill by characters. Exposed via `usage` /
  `usage_text` after the task finishes.
- **Three finish modes for Realtime**: `qwen-audio-*-realtime` closes right
  after `session.finish`; omni models only close the connection; others wait
  for `session.finished`. Chosen automatically by model name, overridable via
  `finish_mode:`.
- **Per-task connection recycling**: one connection, one task. `stop()` /
  `wait_finished` reclaim the socket once `task-finished` arrives (the server
  does not close on its own); a pure timeout keeps the connection so another
  `stop()` can resume; `cancel_keep_connection` keeps it by design; error
  paths fall back to `dispose`.
- **Transport security**: WSS verifies the certificate chain and — where the
  local OpenSSL supports it (`verify_hostname`, standard on Ruby ≥ 3.2) — the
  hostname. The `url:` guard is an exact-host allowlist
  (`dashscope[-intl].aliyuncs.com` / `*.maas.aliyuncs.com`); constructed URLs
  that hide a domain in the path are rejected.
- **Live dialect** (`qwen-audio-3.1-live`, `Qwen::Live`): same
  `/api-ws/v1/realtime` endpoint, completely different event vocabulary —
  `session.input_audio.append` upstream, `session.close` → `session.closed`
  to finish; `session.update` must carry the front model
  (4.0-preview+duplex or 3.1-flash+server_vad) and `delegation` (`none` stays
  silent); voice follows the front model; billed per session second (min 3s).
  Model names are mutually exclusive with the conversation surface, enforced
  locally in both directions.
- **Conversation requires trailing silence ≥ silence_duration_ms after the last
  audio frame** (the CLI adds 1.6s), and finish only after `response.done`.
- **qwen-audio realtime requires a voice** (omitting it fails server-side with
  `The specified voice does not exist`); the CLI fills `longanfengyue_v3.1` per
  model line.
- **Downloading transcription results sends no Authorization and no
  Content-Type on GET**: OSS presigned v1 covers Content-Type in the signature,
  so the extra header yields `SignatureDoesNotMatch`.

## Testing

```bash
ruby test/run.rb   # offline self-check: payloads / naming rules / frame codec / local guards (no network, no key)
```

## Repository layout

```
lib/dashscope.rb                 entry point
lib/dashscope/support.rb         error codes / exception / auth / model routing
lib/dashscope/websocket.rb       RFC 6455 pure-Ruby client (handshake, masking, fragments, ping/pong, CA fallback)
lib/dashscope/task_protocol.rb   run-task / continue-task / finish-task state machine (duplex & out dialects)
lib/dashscope/qwen_channel.rb    OpenAI Realtime-style event channel (three finish modes)
lib/dashscope/http.rb            Model Studio gateway HTTPS + SSE (Net::HTTP)
lib/dashscope/speech/            recognition / two synthesis lines
lib/dashscope/qwen/              conversation / translation / full-duplex Live
lib/dashscope/transcription/     async two-phase / flash
bin/dashscope                    sample CLI (8 capabilities + on-device verified model list)
test/run.rb                      offline self-check
```

## License

Apache License 2.0 — see [LICENSE](LICENSE) and [NOTICE](NOTICE).
