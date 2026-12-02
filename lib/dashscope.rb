# Copyright (c) Alibaba, Inc. and its affiliates.
# frozen_string_literal: true

# 阿里云百炼（DashScope）语音 SDK · Ruby 版。
# 架构与 C# 版对齐：零第三方依赖（仅 Ruby 标准库），同步阻塞 + 回调模型，
# 同一套 240xxx 错误码与模型族路由规则。
#
#   require 'dashscope'
#   bytes = DashScope::Speech::SambertSpeechSynthesizer.new(
#     model: 'sambert-zhichu-v1', format: 'wav', sample_rate: 48_000
#   ).synthesize('白日依山尽，黄河入海流。')

require 'json'
require 'securerandom'

require_relative 'dashscope/support'
require_relative 'dashscope/websocket'
require_relative 'dashscope/task_protocol'
require_relative 'dashscope/qwen_channel'
require_relative 'dashscope/http'
require_relative 'dashscope/speech/funasr_transcriber'
require_relative 'dashscope/speech/synthesizers'
require_relative 'dashscope/qwen/realtime'
require_relative 'dashscope/qwen/live'
require_relative 'dashscope/transcription/file_transcribers'

module DashScope
end
