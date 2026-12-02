# Copyright (c) Alibaba, Inc. and its affiliates.
# frozen_string_literal: true

module DashScope
  module Qwen
    # Qwen-Audio-Live 全双工语音会话（qwen-audio-*-live 专用事件方言）。
    #
    # 与 *-realtime 对话面同为 api-ws/v1/realtime 端点，但事件词汇完全不同：
    # 上行 session.input_audio.append、收尾 session.close（回执 session.closed，
    # 携带最终计费秒数）；session.update 必须携带前台模型 session.model 与
    # 任务委派 session.delegation，缺一服务端直接拒绝。
    #
    # 实测事实（默认空间通用域名，与 C#/PHP 版同一批验证）：
    # - 前台模型二选一：qwen-audio-4.0-realtime-preview（配 turn_detection.type=duplex）、
    #   qwen-audio-3.1-realtime-flash（配 server_vad；发 duplex 报「不支持该轮次模式」）。
    # - delegation.type=none 时会话能建、输入能转写，但模型永不开口——要用 client 或 responses。
    # - 音色跟前台模型走：4.0 用 live 音色（yunshu/xiaoman/wanfeng/qingyou/poxiao/maiya/wulong/xuesong），
    #   3.1 用 _v3.1 合成音色；跨线报 Unsupported voice。
    # - 按会话秒数计费（连接后即计，不足 3 秒按 3 秒），token 账单只出现在 responses 后台事件里。
    class Live
      # session.delegation.created 的任务派发摘要。
      DelegationSummary = Struct.new(:delegation_id, :task_id, :summary, :offset_ms, :context, keyword_init: true)
      # 计费用量：session.usage.updated 的瞬时值与 session.closed 的最终值。
      UsageSummary = Struct.new(:seconds, :context_usage_ratio, keyword_init: true)

      DEFAULTS = {
        url: 'wss://dashscope.aliyuncs.com/api-ws/v1/realtime',
        model: 'qwen-audio-3.1-live',
        front_model: 'qwen-audio-4.0-realtime-preview',
        turn_detection_mode: :duplex, # :duplex / :server_vad / nil（省略，取服务端默认）
        delegation: :client,          # :client / :responses / :none（none 实测模型不开口，仅留作调试）
        responses_model: nil,         # delegation: :responses 时必填的后台模型（如 qwen4-max）
        modalities: %w[text audio],
        vad_threshold: nil,
        vad_silence_ms: nil,
        connect_timeout: 10.0,
        start_timeout: 10.0,
        stop_timeout: 10.0
      }.freeze

      attr_accessor :on_session_ready, :on_user_transcript_delta, :on_assistant_text_delta,
                    :on_assistant_audio_chunk, :on_delegation_created, :on_backend_event,
                    :on_function_call, :on_usage_updated, :on_closed, :on_raw_event, :on_error
      attr_reader :options, :usage

      def initialize(api_key: nil, workspace_id: nil, voice: nil, instructions: nil,
                     tools_json: nil, finish_mode: nil, **rest)
        @options = DEFAULTS.merge(rest)
        Auth.ensure_dashscope_url(@options[:url])
        unless ModelRouting.qwen_audio_live_model?(@options[:model])
          raise Error.new(ErrorCode::ILLEGAL_PARAM,
                          "#{@options[:model]} 不是 qwen-audio-*-live 模型。" \
                          'qwen-audio-*-realtime 请改用 DashScope::Qwen::Conversation。')
        end
        if @options[:delegation].to_s == 'responses' && @options[:responses_model].to_s.strip.empty?
          raise Error.new(ErrorCode::ILLEGAL_PARAM, 'delegation: :responses 必须同时给出 responses_model:。')
        end
        @voice = voice
        @instructions = instructions
        @tools_json = tools_json
        @finish_mode_override = finish_mode
        @usage = nil
        @channel = Internal::QwenRealtimeChannel.new(
          Conversation.build_url(@options[:url], @options[:model]),
          Auth.resolve_api_key(api_key), workspace_id, @options[:connect_timeout]
        )
        @channel.on_server_event = ->(type, root) { handle_server_event(type, root) }
        @channel.on_fault = ->(args) { @on_error&.call(args) }
        @state = :created
      end

      def session_id = @channel.session_id

      # live 方言收尾恒为「发 session.close 等 session.closed」，finish_mode: 可覆盖。
      def finish_mode
        @finish_mode_override || ModelRouting::FINISH_WAIT
      end

      def connect
        raise Error.new(ErrorCode::STATE_INVALID, '会话已建立或已释放。') unless @state == :created

        @channel.connect(self.class.build_session_update(@options.merge(
                                                           voice: @voice, instructions: @instructions,
                                                           tools_json: @tools_json
                                                         )), @options[:start_timeout])
        @state = :connected
        @on_session_ready&.call(@channel.session_id)
      end

      # 上行一帧 16k 单声道 PCM（live 方言事件名与对话面不同）。
      def append_audio(pcm)
        @channel.send_raw_event(Internal::QwenEventFrames.build('session.input_audio.append',
                                                                audio: [pcm].pack('m0')))
      end

      def mute_input = @channel.send_raw_event(Internal::QwenEventFrames.simple('session.input_audio.mute'))
      def unmute_input = @channel.send_raw_event(Internal::QwenEventFrames.simple('session.input_audio.unmute'))

      # 用户文本经 session.item.create 写入。实测：文本项不会触发前台语音回复，
      # 需要开口的场景请上行音频；回传前台函数结果请用 send_function_call_output。
      def send_user_text(text)
        send_item({ role: 'user', type: 'message', content: [{ type: 'input_text', text: text }] })
      end

      def send_item(item)
        @channel.send_raw_event(Internal::QwenEventFrames.build('session.item.create', item: item))
      end

      # 前台函数结果回传（on_function_call 收到后回）。
      def send_function_call_output(call_id, output_json)
        send_item({ type: 'function_call_output', call_id: call_id, output: output_json })
      end

      # client 委派三件套：进度 / 追问 / 结果，delegation_id 取自 on_delegation_created。
      def send_thinking(delegation_id, content, start_ms: nil, end_ms: nil)
        append_with_delegation('session.thinking.append', delegation_id, content, start_ms, end_ms)
      end

      def send_instruction(delegation_id, content, start_ms: nil, end_ms: nil)
        append_with_delegation('session.instruction.append', delegation_id, content, start_ms, end_ms)
      end

      def send_commentary(delegation_id = nil, content = nil, error_message: nil, start_ms: nil, end_ms: nil)
        body = { content: content, start_ms: start_ms, end_ms: end_ms }.compact
        body[:delegation_id] = delegation_id unless delegation_id.nil?
        body[:error] = { message: error_message } unless error_message.nil?
        @channel.send_raw_event(Internal::QwenEventFrames.build('session.commentary.append', body))
      end

      # responses 委派：后台输入项与启动生成；后台事件从 on_backend_event 读。
      def append_backend_item(item)
        @channel.send_raw_event(Internal::QwenEventFrames.build('response.item.create', item: item))
      end

      def create_backend_response(response_options = nil)
        body = response_options ? { response: response_options } : {}
        @channel.send_raw_event(Internal::QwenEventFrames.build('response.create', body))
      end

      # 逃生通道：透传任意事件帧。
      def send_raw_event(frame_json)
        @channel.send_raw_event(frame_json)
      end

      def pump(timeout = 0.05)
        @channel.pump(timeout)
      end

      def pump_until(timeout)
        deadline = Time.now + timeout
        until yield
          return if Time.now > deadline

          @channel.pump(0.05)
        end
      end

      # 收尾：发 session.close，等 session.closed（最终 usage.seconds 在其报文里），然后断开。
      def finish
        return if @state == :finished

        @channel.finish(Internal::QwenEventFrames.simple('session.close'), finish_mode, @options[:stop_timeout])
        @state = :finished
      end

      def abort
        @channel.abort!
        @state = :finished
      end

      # live 方言的 session.update：session.model（前台模型）与 session.delegation 为必选。
      def self.build_session_update(o)
        session = { model: o[:front_model] }
        session[:modalities] = o[:modalities] if o[:modalities]
        session[:voice] = o[:voice] if o[:voice]
        session[:instructions] = o[:instructions] if o[:instructions]
        if o[:tools_json]
          tools = begin
            JSON.parse(o[:tools_json])
          rescue JSON::ParserError
            nil
          end
          session[:tools] = tools if tools.is_a?(Array)
        end
        case o[:turn_detection_mode]
        when nil then # 省略字段，取服务端默认（duplex）
        when :server_vad
          session[:turn_detection] = {
            type: 'server_vad',
            threshold: o[:vad_threshold],
            silence_duration_ms: o[:vad_silence_ms] || 800
          }.compact
        else session[:turn_detection] = { type: 'duplex' }
        end
        delegation = { type: o[:delegation].to_s }
        delegation[:responses] = { model: o[:responses_model] } if delegation[:type] == 'responses'
        session[:delegation] = delegation
        Internal::QwenEventFrames.build('session.update', session: session)
      end

      private

      def append_with_delegation(type, delegation_id, content, start_ms, end_ms)
        body = { delegation_id: delegation_id, content: content, start_ms: start_ms, end_ms: end_ms }.compact
        @channel.send_raw_event(Internal::QwenEventFrames.build(type, body))
      end

      def handle_server_event(type, root)
        case type
        when 'session.input_audio.muted', 'session.input_audio.unmuted'
          @on_raw_event&.call(type, root)
        when 'session.input_transcript.delta'
          @on_user_transcript_delta&.call(root['delta'].to_s, root['start_ms'], root['end_ms'])
        when 'session.output_transcript.delta'
          @on_assistant_text_delta&.call(root['delta'].to_s, root['start_ms'], root['end_ms'])
        when 'session.output_audio.delta'
          b64 = root['delta']
          @on_assistant_audio_chunk&.call(b64.unpack1('m'), root['start_ms'], root['end_ms']) if b64.is_a?(String) && !b64.empty?
        when 'session.delegation.created'
          summary = DelegationSummary.new(delegation_id: root['delegation_id'], task_id: root['task_id'],
                                          summary: root['summary'], offset_ms: root['offset_ms'],
                                          context: root['context'])
          @on_delegation_created&.call(summary, root)
        when 'session.event'
          handle_frontend_event(root)
        when 'response.event'
          inner = root['event'] || {}
          # 后台模型 token 账单随内层 response.completed 返回，从 on_backend_event 自行读取。
          @on_backend_event&.call(inner['type'].to_s, root)
        when 'session.usage.updated'
          @usage = UsageSummary.new(seconds: root.dig('usage', 'seconds'),
                                    context_usage_ratio: root.dig('context_window', 'usage_ratio'))
          @on_usage_updated&.call(@usage)
        when 'session.closed'
          @usage = UsageSummary.new(seconds: root.dig('usage', 'seconds'),
                                    context_usage_ratio: @usage&.context_usage_ratio)
          @on_closed&.call(root['reason'].to_s, @usage)
        when 'error'
          @on_error&.call(ErrorEventArgs.new(code: ErrorCode::SERVER_ERROR,
                                             server_error_code: root.dig('error', 'code'),
                                             server_error_message: root.dig('error', 'message'),
                                             task_id: session_id))
        else
          @on_raw_event&.call(type, root)
        end
      end

      def handle_frontend_event(root)
        event = root['event'] || {}
        item = event['item'] || {}
        if item['type'] == 'function_call'
          @on_function_call&.call(item['call_id'].to_s, item['name'], item['arguments'])
        else
          @on_raw_event&.call("session.event:#{event['type']}", root)
        end
      end
    end
  end
end
