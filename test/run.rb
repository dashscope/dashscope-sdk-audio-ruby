# Copyright (c) Alibaba, Inc. and its affiliates.
# frozen_string_literal: true

# 离线单元自检：payload 组包、命名规则、收尾三态、帧编解码、本地拦截。
# 不联网、不需要 Key —— 与 tests/run.php（PHP）、tests/DashScope.Tests（C#）同一职责。

require 'tmpdir'
require_relative '../lib/dashscope'

$pass = 0
$fail = 0

def ok(name, cond)
  if cond
    $pass += 1
    puts "  ✓ #{name}"
  else
    $fail += 1
    puts "  ✗ #{name}"
  end
end

def throws(name, code = nil)
  yield
  ok(name, false)
rescue DashScope::Error => e
  ok(name, code.nil? || e.code == code)
end

puts '== FrameCodec =='
frame = DashScope::Internal::FrameCodec.encode(DashScope::Internal::WebSocket::OP_TEXT, '白日依山尽')
buf = frame.b
d = DashScope::Internal::FrameCodec.try_decode(buf)
ok '文本帧 encode→decode 往返一致', d && d[:data].b == '白日依山尽'.b && d[:op] == 1 && buf.empty?
big = Random.new.bytes(70_000)
buf2 = DashScope::Internal::FrameCodec.encode(2, big)
d2 = DashScope::Internal::FrameCodec.try_decode(buf2)
ok '64 位长度帧往返一致', d2 && d2[:data] == big
payload = 'x' * 300
raw = (([0x81].pack('C') + [126].pack('C') + [payload.bytesize].pack('n')) + payload).b
buf3 = raw.b
d3 = DashScope::Internal::FrameCodec.try_decode(buf3)
ok '未掩码服务端帧可解', d3 && d3[:data] == payload
buf4 = raw.byteslice(0, 10)
before = buf4.dup
ok '数据不完整返回 nil 且不动缓冲', DashScope::Internal::FrameCodec.try_decode(buf4).nil? && buf4 == before

# RFC 6455 §5.6 外部固定样本：解码器对着标准字节验证，防「自家编解码同错自洽」
f1 = "\x81\x05Hello".b
d1 = DashScope::Internal::FrameCodec.try_decode(f1)
ok 'RFC 向量：单帧文本 Hello', d1 && d1[:op] == 1 && d1[:data] == 'Hello' && f1.empty?
mask_frame = [0x81, 0x85, 0x37, 0xFA, 0x21, 0x3D].pack('C*').b +
             'Hello'.bytes.each_with_index.map { |b, i| b ^ [0x37, 0xFA, 0x21, 0x3D][i % 4] }.pack('C*').b
d2 = DashScope::Internal::FrameCodec.try_decode(mask_frame)
ok 'RFC 向量：掩码帧按 RFC 掩码解出 Hello', d2 && d2[:data] == 'Hello' && mask_frame.empty?
big_n = 300
f3 = ([0x82, 0x7F].pack('CC') + [big_n].pack('Q>') + ('q' * big_n)).b
d3 = DashScope::Internal::FrameCodec.try_decode(f3)
ok 'RFC 向量：127 扩展长度二进制帧', d3 && d3[:op] == 2 && d3[:data] == 'q' * big_n
fc = DashScope::Internal::WebSocket.allocate
side_a, side_b = UNIXSocket.pair
side_b.write("\x01\x03Fra".b)          # 分片帧 1：fin=0 op=1
side_b.write("\x89\x00".b)             # PING 穿插
side_b.write("\x00\x03gme".b)          # 续帧 fin=0 op=0
side_b.write("\x80\x02nt".b)           # 尾帧 fin=1 op=0
fc.instance_variable_set(:@sock, side_a)
fc.instance_variable_set(:@closed, false)
fc.instance_variable_set(:@rbuf, ''.b)
fc.instance_variable_set(:@frag_op, nil)
fc.instance_variable_set(:@frag_buf, nil)
msg = nil
20.times { msg ||= fc.read_message(0.2) }
ok '分片跨帧+PING 穿插：组出完整消息且 pong 已回应', msg && msg[:data] == 'Fragment' && msg[:op] == 1
pong = side_b.read_nonblock(64, exception: false)
ok 'PING 自动回 PONG', pong.is_a?(String) && pong.getbyte(0) == 0x8A
side_a.close
side_b.close

puts '== 模型命名规则 =='
MR = DashScope::ModelRouting
ok 'fun-asr-realtime 是实时族', MR.realtime_transcription_model?('fun-asr-realtime')
ok '快照同族', MR.realtime_transcription_model?('fun-asr-realtime-2026-02-28')
ok 'fun-asr 是异步文件族', MR.async_file_trans_model?('fun-asr')
ok 'fun-asr-flash-… 是 Flash 族', MR.flash_file_trans_model?('fun-asr-flash-2026-06-15')
ok 'fun-asr 不算 Flash 族（前缀互含不能 substring）', !MR.flash_file_trans_model?('fun-asr')
ok 'qwen-audio-3.1-asr-flash 是 Flash', MR.flash_file_trans_model?('qwen-audio-3.1-asr-flash')
ok '…-streaming 是实时而非 Flash', MR.realtime_transcription_model?('qwen-audio-3.1-asr-flash-streaming')
ok 'cosyvoice 合成族', MR.cosyvoice_model?('cosyvoice-v3-flash')
ok 'qwen-audio tts 变体族', MR.qwen_audio_tts_model?('qwen-audio-3.1-tts-plus') && MR.qwen_audio_tts_model?('qwen-audio-3.0-tts-flash')
ok 'sambert 判定：-v1 结尾', MR.sambert_model?('sambert-zhimiao-emo-v1') && !MR.sambert_model?('sambert-zhichu-v2')
ok 'omni realtime 判定', MR.qwen_omni_realtime_model?('qwen3.5-omni-plus-realtime') && !MR.qwen_omni_realtime_model?('qwen-audio-3.1-realtime-plus')
ok '收尾三态', MR.realtime_finish_mode('qwen-audio-3.1-realtime-plus') == MR::FINISH_WITHOUT_WAIT &&
   MR.realtime_finish_mode('qwen3.8-omni-flash-realtime') == MR::CLOSE_ONLY &&
   MR.realtime_finish_mode('qwen3.5-livetranslate-flash-realtime') == MR::FINISH_WAIT

puts '== 鉴权与地址护栏 =='
ENV['DASHSCOPE_API_KEY'] = 'sk-env-test'
throws('拒绝老 NLS 网关地址', 240_001) { DashScope::Auth.ensure_dashscope_url('wss://nls-gateway.cn-shanghai.aliyuncs.com/ws/v1') }
throws('拒绝「路径含 dashscope」的构造域', 240_001) { DashScope::Auth.ensure_dashscope_url('https://evil.example/dashscope') }
throws('拒绝「前缀仿冒」域', 240_001) { DashScope::Auth.ensure_dashscope_url('https://dashscope.aliyuncs.com.evil.example/') }
throws('拒绝主机名缺失', 240_001) { DashScope::Auth.ensure_dashscope_url('wss://:443/x') }
ok 'maas 专属域名放行', (DashScope::Auth.ensure_dashscope_url('wss://x.cn-beijing.maas.aliyuncs.com/api-ws/v1/inference'); true)
ok '通用/国际站域名放行', (DashScope::Auth.ensure_dashscope_url('wss://dashscope.aliyuncs.com/api-ws/v1/inference');
                           DashScope::Auth.ensure_dashscope_url('https://dashscope-intl.aliyuncs.com/api/v1/tasks/t'); true)
ok '环境变量兜底取到 Key', DashScope::Auth.resolve_api_key(nil) == 'sk-env-test'
ENV.delete('DASHSCOPE_API_KEY')
throws('缺 Key 报 240002', 240_002) { DashScope::Auth.resolve_api_key(nil) }
ENV['DASHSCOPE_API_KEY'] = 'sk-env-test'

puts '== WebSocket 握手超时（本地假服务端，不联网）=='
require 'socket'
silent = TCPServer.new('127.0.0.1', 0)
silent_port = silent.addr[1]
silence_peer = Thread.new { s = silent.accept; sleep 5; s.close rescue nil }
t0 = Time.now
throws('握手读超时报 240091（connect_timeout 生效）', 240_091) do
  DashScope::Internal::WebSocket.new.connect("ws://127.0.0.1:#{silent_port}", 'sk-x', nil, 1.0)
end
elapsed = Time.now - t0
ok "超时在 3s 内返回（实测 #{elapsed.round(1)}s，修复前会挂死）", elapsed < 3.0
silence_peer.kill
silent.close

puts '== ASR run-task payload =='
p1 = DashScope::Speech::FunAsrSpeechTranscriber.build_run_task_payload(
  DashScope::Speech::FunAsrSpeechTranscriber::DEFAULTS.merge(
    model: 'fun-asr-flash-8k-realtime', sample_rate: 8000, max_sentence_silence: 800,
    speech_noise_threshold: -2.0, vocabulary: { '百炼' => 5 }
  )
)
json1 = JSON.generate(p1)
ok 'task_group/task/function 固定值', p1[:task_group] == 'audio' && p1[:task] == 'asr' && p1[:function] == 'recognition'
ok '空 input 序列化为 {}', json1.include?('"input":{}')
ok '参数落位', p1[:parameters][:sample_rate] == 8000 && p1[:parameters][:max_sentence_silence] == 800
ok 'speech_noise_threshold ≤ -2 被过滤', !p1[:parameters].key?(:speech_noise_threshold)
ok '即时热词落位', p1[:parameters][:vocabulary]['百炼'] == 5

puts '== CosyVoice run-task payload =='
cp = DashScope::Speech::CosyVoiceSpeechSynthesizer.build_run_task_payload(
  DashScope::Speech::CosyVoiceSpeechSynthesizer::DEFAULTS.merge(model: 'cosyvoice-v2', voice: 'longxiaochun_v2', bit_rate: 32, seed: 7)
)
ok '文本不在 run-task 里（duplex 方言）', cp[:input] == {}
ok '音色与格式下发', cp[:parameters][:voice] == 'longxiaochun_v2' && cp[:parameters][:format] == 'pcm'
ok 'bit_rate/seed 落位', cp[:parameters][:bit_rate] == 32 && cp[:parameters][:seed] == 7
ok '未开启的 aigc 字段不下发', !cp[:parameters].key?(:aigc_propagator)

puts '== Sambert run-task payload（单发方言核心差异）=='
sp = DashScope::Speech::SambertSpeechSynthesizer.build_run_task_payload(
  DashScope::Speech::SambertSpeechSynthesizer::DEFAULTS.merge(format: 'mp3', sample_rate: 48_000, word_timestamp_enabled: true),
  '床前明月光'
)
sjson = JSON.generate(sp)
ok 'input.text 一次性携带全文本', sp[:input][:text] == '床前明月光'
ok '报文里没有 voice', !sjson.include?('"voice"')
ok 'text_type 固定 PlainText', sp[:parameters][:text_type] == 'PlainText'
ok '时间戳开关默认显式下发', sp[:parameters][:word_timestamp_enabled] == true && sp[:parameters][:phoneme_timestamp_enabled] == false

puts '== Qwen session.update =='
su = JSON.parse(DashScope::Qwen::Conversation.build_session_update(
  DashScope::Qwen::Conversation::DEFAULTS.merge(voice: 'Tina', modalities: ['audio'], turn_detection_mode: :push_to_talk)
))
ok 'event_id/type 在位', su['type'] == 'session.update' && su['event_id'].length == 32
ok 'push-to-talk 显式 null（协议三态）', su['session'].key?('turn_detection') && su['session']['turn_detection'].nil?
ok 'modalities 落位', su['session']['modalities'] == ['audio']
su2 = JSON.parse(DashScope::Qwen::Conversation.build_session_update(DashScope::Qwen::Conversation::DEFAULTS.merge(vad_threshold: 0.5)))
ok 'server_vad 默认静音 800ms', su2['session']['turn_detection']['type'] == 'server_vad' &&
                                 su2['session']['turn_detection']['silence_duration_ms'] == 800
tu = JSON.parse(DashScope::Qwen::Translator.build_session_update(
  DashScope::Qwen::Translator::DEFAULTS.merge(source_language: 'zh', corpus_phrases: { '百炼' => 'Bailian' })
))
ok '翻译面：识别模型+语种+热词', tu['session']['input_audio_transcription']['model'] == 'qwen3-asr-flash-realtime' &&
                                 tu['session']['translation']['language'] == 'en' &&
                                 tu['session']['translation']['corpus']['phrases']['百炼'] == 'Bailian'
ok 'URL 拼 model query', DashScope::Qwen::Conversation.build_url('wss://h/api-ws/v1/realtime', 'm-1') == 'wss://h/api-ws/v1/realtime?model=m-1'

puts '== Live 全双工方言 =='
LV = DashScope::Qwen::Live
lv1 = JSON.parse(LV.build_session_update(
  LV::DEFAULTS.merge(front_model: 'qwen-audio-3.1-realtime-flash', delegation: :responses,
                     responses_model: 'qwen4-max', voice: 'longanfengyue_v3.1', turn_detection_mode: :server_vad)
))
ok 'session.model + delegation.responses 必选落位',
   lv1['session']['model'] == 'qwen-audio-3.1-realtime-flash' &&
   lv1['session']['delegation']['type'] == 'responses' &&
   lv1['session']['delegation']['responses']['model'] == 'qwen4-max'
ok 'server_vad 默认静音 800ms', lv1['session']['turn_detection']['type'] == 'server_vad' &&
                                 lv1['session']['turn_detection']['silence_duration_ms'] == 800
lv2 = JSON.parse(LV.build_session_update(LV::DEFAULTS))
ok '默认 4.0 前端 + duplex + client 委派', lv2['session']['turn_detection']['type'] == 'duplex' &&
                                           lv2['session']['delegation']['type'] == 'client' &&
                                           !lv2['session'].key?('voice')
lv3 = JSON.parse(LV.build_session_update(LV::DEFAULTS.merge(turn_detection_mode: nil)))
ok 'turn_detection 省略=取服务端默认', !lv3['session'].key?('turn_detection')
ok 'live 族名判定（含变体，不误伤 realtime）',
   DashScope::ModelRouting.qwen_audio_live_model?('qwen-audio-3.1-live') &&
   DashScope::ModelRouting.qwen_audio_live_model?('qwen-audio-3.1-live-2026-11-20') &&
   !DashScope::ModelRouting.qwen_audio_live_model?('qwen-audio-3.1-realtime-plus')
throws('对话面收到 live 名字被本地拦截', 240_002) { DashScope::Qwen::Conversation.new(model: 'qwen-audio-3.1-live') }
throws('live 面收到非 live 名字被本地拦截', 240_002) { LV.new(model: 'qwen-audio-3.1-realtime-plus') }
throws('responses 委派缺后台模型被拦', 240_002) { LV.new(delegation: :responses) }

puts '== 转写两面本地拦截 =='
client = DashScope::Transcription::FileTranscriber.new
throws('异步面拒绝 Flash 名字', 240_002) do
  client.submit(DashScope::Transcription::FileTranscriber::Request.new(model: 'qwen-audio-3.1-asr-flash', file_urls: ['https://x/a.wav']))
end
throws('异步面拒绝实时名字', 240_002) do
  client.submit(DashScope::Transcription::FileTranscriber::Request.new(model: 'fun-asr-realtime', file_urls: ['https://x/a.wav']))
end
body = JSON.parse(DashScope::Transcription::FileTranscriber.build_submit_body(
  DashScope::Transcription::FileTranscriber::Request.new(model: 'fun-asr', file_urls: ['https://x/a.wav'], diarization_enabled: true)
))
ok '提交体：parameters 恒输出 + 说话人分离', body['parameters'] && body['parameters']['diarization_enabled'] == true && body['parameters']['channel_id'] == [0]
tmp = "#{Dir.tmpdir}/t_#{Process.pid}.wav"
File.binwrite(tmp, 'RIFF....WAVEfake')
data = DashScope::Transcription::FlashFileTranscriber.resolve_audio(
  DashScope::Transcription::FlashFileTranscriber::Request.new(audio: tmp, format: 'wav')
)
File.delete(tmp)
ok 'Flash 面本地文件转 Data URI', data.start_with?('data:audio/wav;base64,')
fc = DashScope::Transcription::FlashFileTranscriber.new
throws('Flash 面拒绝异步名字', 240_002) do
  fc.transcribe(DashScope::Transcription::FlashFileTranscriber::Request.new(model: 'fun-asr', audio: 'https://x/a.wav'))
end

puts '== 计费回执格式化 =='
ok 'qwen-audio 形态：字符+token',
   DashScope::Speech::CosyVoiceSpeechSynthesizer.format_usage(
     { 'input_tokens' => 14, 'output_tokens' => 32, 'total_tokens' => 46, 'characters' => 26 }) == '字符 26，token 14+32=46'
ok 'cosyvoice 形态：仅字符',
   DashScope::Speech::CosyVoiceSpeechSynthesizer.format_usage({ 'characters' => 13 }) == '字符 13'

puts "\n通过 #{$pass}，失败 #{$fail}"
exit($fail.zero? ? 0 : 1)
