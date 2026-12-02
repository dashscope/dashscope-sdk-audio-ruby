# Copyright (c) Alibaba, Inc. and its affiliates.
# frozen_string_literal: true

module DashScope
  module Qwen
    # Qwen 音频实时对话（OpenAI Realtime 风格事件协议，单连接会话）。
    # 上行 16k 单声道 16bit PCM（base64 内嵌）；下行应答音频 24k PCM。
    #
    # 注意：送完音频要补 ≥ silence_duration_ms 的静音让服务端 VAD 判尾（实测不补整轮悬着），
    # 并在本轮 response.done 之后再 finish()。
    class Conversation
      ResponseSummary = Struct.new(:status, :failure_reason, :total_tokens, :input_tokens, :output_tokens,
                                   :audio_input_tokens, :audio_output_tokens, keyword_init: true)

      DEFAULTS = {
        url: 'wss://dashscope.aliyuncs.com/api-ws/v1/realtime',
        model: 'qwen-audio-3.1-realtime-plus',
        modalities: %w[text audio],
        turn_detection_mode: :server_vad, # :server_vad / :smart_turn / :push_to_talk
        connect_timeout: 10.0,
        start_timeout: 10.0,
        stop_timeout: 10.0
      }.freeze

      attr_accessor :on_session_ready, :on_user_speech_started, :on_user_speech_stopped,
                    :on_user_transcript_updated, :on_user_transcript_completed,
                    :on_assistant_text_delta, :on_assistant_text_completed,
                    :on_assistant_audio_chunk, :on_assistant_audio_completed,
                    :on_function_call, :on_response_completed, :on_raw_event, :on_error
      attr_reader :options

      def initialize(api_key: nil, workspace_id: nil, voice: nil, enable_speech_emotion: nil,
                     instructions: nil, max_history_turns: nil, tools_json: nil,
                     vad_threshold: nil, vad_silence_ms: nil, finish_mode: nil, **rest)
        @options = DEFAULTS.merge(rest)
        Auth.ensure_dashscope_url(@options[:url])
        if ModelRouting.qwen_audio_live_model?(@options[:model])
          raise Error.new(ErrorCode::ILLEGAL_PARAM,
                          "#{@options[:model]} 是 Live 全双工方言（session.input_audio.append / session.close），" \
                          '请改用 DashScope::Qwen::Live。')
        end
        @voice = voice
        @enable_speech_emotion = enable_speech_emotion
        @instructions = instructions
        @max_history_turns = max_history_turns
        @tools_json = tools_json
        @vad_threshold = vad_threshold
        @vad_silence_ms = vad_silence_ms
        @finish_mode_override = finish_mode
        @channel = Internal::QwenRealtimeChannel.new(
          self.class.build_url(@options[:url], @options[:model]),
          Auth.resolve_api_key(api_key), workspace_id, @options[:connect_timeout]
        )
        @channel.on_server_event = ->(type, root) { handle_server_event(type, root) }
        @channel.on_fault = ->(args) { @on_error&.call(args) }
        @state = :created
      end

      def session_id = @channel.session_id

      def finish_mode
        @finish_mode_override || ModelRouting.realtime_finish_mode(@options[:model])
      end

      def connect
        raise Error.new(ErrorCode::STATE_INVALID, '会话已建立或已释放。') unless @state == :created

        @channel.connect(self.class.build_session_update(@options.merge(
                                                           voice: @voice, enable_speech_emotion: @enable_speech_emotion,
                                                           instructions: @instructions, max_history_turns: @max_history_turns,
                                                           tools_json: @tools_json, vad_threshold: @vad_threshold,
                                                           vad_silence_ms: @vad_silence_ms
                                                         )), @options[:start_timeout])
        @state = :connected
        @on_session_ready&.call(@channel.session_id)
      end

      # 上行一帧音频（内部 base64 后以 input_audio_buffer.append 发送）。
      def append_audio(pcm)
        @channel.send_raw_event(Internal::QwenEventFrames.build('input_audio_buffer.append',
                                                                audio: [pcm].pack('m0')))
      end

      # push-to-talk：提交当前输入缓冲。
      def commit_audio
        @channel.send_raw_event(Internal::QwenEventFrames.simple('input_audio_buffer.commit'))
      end

      # push-to-talk：触发模型应答；以 on_response_completed（response.done）判本轮结束。
      def create_response(response_options = nil)
        body = response_options ? { response: response_options } : {}
        @channel.send_raw_event(Internal::QwenEventFrames.build('response.create', body))
      end

      def send_item(item)
        @channel.send_raw_event(Internal::QwenEventFrames.build('conversation.item.create', item: item))
      end

      # 便捷方法：回传工具调用结果。发出后 SDK 不替你 create_response。
      def send_function_call_output(call_id, output_json)
        send_item({ type: 'function_call_output', call_id: call_id, output: output_json })
      end

      # 逃生通道：透传任意事件帧。
      def send_raw_event(frame_json)
        @channel.send_raw_event(frame_json)
      end

      # 收取并分发至多一帧事件。
      def pump(timeout = 0.05)
        @channel.pump(timeout)
      end

      # 持续收事件直到块返回真或超时。
      def pump_until(timeout)
        deadline = Time.now + timeout
        until yield
          return if Time.now > deadline

          @channel.pump(0.05)
        end
      end

      # 优雅收尾：按 finish_mode 发 session.finish 并决定是否等回执，然后断开。
      def finish
        return if @state == :finished

        @channel.finish(Internal::QwenEventFrames.simple('session.finish'), finish_mode, @options[:stop_timeout])
        @state = :finished
      end

      # 立即断开（不发协议帧，丢弃在途结果）。
      def abort
        @channel.abort!
        @state = :finished
      end

      def self.build_url(base_url, model)
        sep = base_url.include?('?') ? '&' : '?'
        "#{base_url}#{sep}model=#{URI.encode_www_form_component(model)}"
      end

      def self.build_session_update(o)
        session = {}
        session[:modalities] = o[:modalities] if o[:modalities]
        session[:voice] = o[:voice] if o[:voice]
        session[:enable_speech_emotion] = o[:enable_speech_emotion] unless o[:enable_speech_emotion].nil?
        session[:instructions] = o[:instructions] if o[:instructions]
        session[:max_history_turns] = o[:max_history_turns] if o[:max_history_turns]
        if o[:tools_json]
          tools = begin
            JSON.parse(o[:tools_json])
          rescue JSON::ParserError
            nil
          end
          session[:tools] = tools if tools.is_a?(Array)
        end
        # push-to-talk 必须显式 null（协议三态，省略字段不等于关闭）
        session[:turn_detection] = case o[:turn_detection_mode]
                                   when :push_to_talk then nil
                                   when :smart_turn then { type: 'smart_turn' }
                                   else
                                     {
                                       type: 'server_vad',
                                       threshold: o[:vad_threshold],
                                       silence_duration_ms: o[:vad_silence_ms] || 800
                                     }.compact
                                   end
        Internal::QwenEventFrames.build('session.update', session: session)
      end

      private

      def handle_server_event(type, root)
        case type
        when 'input_audio_buffer.speech_started'
          @on_user_speech_started&.call(root['audio_start_ms'].to_i, root['item_id'])
        when 'input_audio_buffer.speech_stopped'
          @on_user_speech_stopped&.call(root['audio_end_ms'].to_i, root['item_id'])
        # 协议怪癖：增量文本常在 stash 字段而非 text，自动兜底
        when 'conversation.item.input_audio_transcription.delta',
             'conversation.item.input_audio_transcription.text'
          text = root['text'].to_s.empty? ? root['stash'].to_s : root['text'].to_s
          @on_user_transcript_updated&.call(text, root['item_id'])
        when 'conversation.item.input_audio_transcription.completed'
          @on_user_transcript_completed&.call(root['transcript'].to_s, root['item_id'])
        when 'response.audio_transcript.delta', 'response.text.delta'
          @on_assistant_text_delta&.call(root['delta'].to_s, root['item_id'])
        when 'response.audio_transcript.text', 'response.text.text'
          @on_assistant_text_delta&.call(root['text'].to_s, root['item_id'])
        when 'response.audio_transcript.done', 'response.text.done'
          @on_assistant_text_completed&.call((root['transcript'] || root['text']).to_s, root['item_id'])
        when 'response.audio.delta'
          b64 = root['delta']
          @on_assistant_audio_chunk&.call(b64.unpack1('m')) if b64.is_a?(String) && !b64.empty?
        when 'response.audio.done'
          @on_assistant_audio_completed&.call
        when 'response.done'
          handle_response_done(root)
        when 'error'
          @on_error&.call(ErrorEventArgs.new(code: ErrorCode::SERVER_ERROR,
                                             server_error_code: root.dig('error', 'code'),
                                             server_error_message: root.dig('error', 'message'),
                                             task_id: session_id))
        else
          @on_raw_event&.call(type, root)
        end
      end

      def handle_response_done(root)
        response = root['response'] || {}
        (response['output'] || []).each do |item|
          next unless item['type'] == 'function_call'

          @on_function_call&.call(item['call_id'].to_s, item['name'], item['arguments'])
        end
        usage = response['usage'] || {}
        @on_response_completed&.call(ResponseSummary.new(
                                       status: response['status'],
                                       failure_reason: Internal::QwenEventFrames.failure_reason(response),
                                       total_tokens: usage['total_tokens'],
                                       input_tokens: usage['input_tokens'],
                                       output_tokens: usage['output_tokens'],
                                       audio_input_tokens: usage.dig('input_tokens_details', 'audio_tokens'),
                                       audio_output_tokens: usage.dig('output_tokens_details', 'audio_tokens')
                                     ))
      end
    end

    # Qwen 实时翻译（OpenAI Realtime 风格事件协议，恒为服务端 VAD 流水线）。
    class Translator
      DEFAULTS = {
        url: 'wss://dashscope.aliyuncs.com/api-ws/v1/realtime',
        model: 'qwen3.5-livetranslate-flash-realtime',
        modalities: %w[text audio],
        voice: nil,
        voice_clone_frequency: 'once',
        sample_rate: 16_000,
        input_audio_format: 'pcm',
        output_audio_format: nil,
        transcription_model: 'qwen3-asr-flash-realtime',
        source_language: nil,
        target_language: 'en',
        vad_threshold: 0.5,
        vad_silence_ms: 1000,
        connect_timeout: 10.0,
        start_timeout: 10.0,
        stop_timeout: 10.0
      }.freeze

      attr_accessor :on_session_ready, :on_source_transcript_updated, :on_source_transcript_completed,
                    :on_translation_text_delta, :on_translation_completed,
                    :on_translated_audio_chunk, :on_audio_completed, :on_raw_event, :on_error
      attr_reader :options

      def initialize(api_key: nil, workspace_id: nil, enable_voice_clone: nil,
                     skip_same_language_text: nil, skip_same_language_audio: nil,
                     corpus_phrases: nil, enable_debug_info: nil, finish_mode: nil, **rest)
        @options = DEFAULTS.merge(rest)
        Auth.ensure_dashscope_url(@options[:url])
        @enable_voice_clone = enable_voice_clone
        @skip_text = skip_same_language_text
        @skip_audio = skip_same_language_audio
        @corpus = corpus_phrases
        @debug = enable_debug_info
        @finish_mode_override = finish_mode
        @channel = Internal::QwenRealtimeChannel.new(
          Conversation.build_url(@options[:url], @options[:model]),
          Auth.resolve_api_key(api_key), workspace_id, @options[:connect_timeout]
        )
        @channel.on_server_event = ->(type, root) { handle_server_event(type, root) }
        @channel.on_fault = ->(args) { @on_error&.call(args) }
        @state = :created
      end

      def session_id = @channel.session_id

      def connect
        raise Error.new(ErrorCode::STATE_INVALID, '会话已建立或已释放。') unless @state == :created

        @channel.connect(self.class.build_session_update(@options.merge(
                                                           enable_voice_clone: @enable_voice_clone,
                                                           skip_same_language_text: @skip_text,
                                                           skip_same_language_audio: @skip_audio,
                                                           corpus_phrases: @corpus,
                                                           enable_debug_info: @debug
                                                         )), @options[:start_timeout])
        @state = :connected
        @on_session_ready&.call(@channel.session_id)
      end

      def append_audio(pcm)
        @channel.send_raw_event(Internal::QwenEventFrames.build('input_audio_buffer.append',
                                                                audio: [pcm].pack('m0')))
      end

      # 上行一帧图像（视频翻译）。
      def append_image(image_base64)
        @channel.send_raw_event(Internal::QwenEventFrames.build('input_image_buffer.append',
                                                                image: image_base64))
      end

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

      # 收尾：翻译面服务端认 session.finished 回执；实测无需补静音，finish 会冲出最后一段。
      def finish
        return if @state == :finished

        mode = @finish_mode_override || ModelRouting.realtime_finish_mode(@options[:model])
        @channel.finish(Internal::QwenEventFrames.simple('session.finish'), mode, @options[:stop_timeout])
        @state = :finished
      end

      def abort
        @channel.abort!
        @state = :finished
      end

      def self.build_session_update(o)
        session = {
          modalities: o[:modalities],
          sample_rate: o[:sample_rate],
          input_audio_format: o[:input_audio_format],
          voice: o[:voice],
          output_audio_format: o[:output_audio_format],
          enable_debug_info: o[:enable_debug_info]
        }.compact
        unless o[:enable_voice_clone].nil?
          session[:enable_voice_clone] = o[:enable_voice_clone]
          session[:voice_clone_options] = { frequency: o[:voice_clone_frequency] } if o[:enable_voice_clone] == true
        end
        if o[:transcription_model] || o[:source_language]
          session[:input_audio_transcription] = { model: o[:transcription_model], language: o[:source_language] }.compact
        end
        session[:turn_detection] = { type: 'server_vad', threshold: o[:vad_threshold],
                                     silence_duration_ms: o[:vad_silence_ms] }.compact
        translation = { language: o[:target_language] }
        skip = { skip_text: o[:skip_same_language_text], skip_audio: o[:skip_same_language_audio] }.compact
        translation[:same_language_skip_options] = skip unless skip.empty?
        translation[:corpus] = { phrases: o[:corpus_phrases] } if o[:corpus_phrases] && !o[:corpus_phrases].empty?
        session[:translation] = translation
        Internal::QwenEventFrames.build('session.update', session: session)
      end

      private

      def handle_server_event(type, root)
        case type
        when 'conversation.item.input_audio_transcription.delta',
             'conversation.item.input_audio_transcription.text'
          text = root['text'].to_s.empty? ? root['stash'].to_s : root['text'].to_s
          @on_source_transcript_updated&.call(text, root['item_id'])
        when 'conversation.item.input_audio_transcription.completed'
          @on_source_transcript_completed&.call(root['transcript'].to_s, root['item_id'])
        when 'response.audio_transcript.delta', 'response.text.delta'
          @on_translation_text_delta&.call(root['delta'].to_s, root['item_id'])
        when 'response.audio_transcript.done', 'response.text.done'
          @on_translation_completed&.call((root['transcript'] || root['text']).to_s, root['item_id'])
        when 'response.audio.delta'
          b64 = root['delta']
          @on_translated_audio_chunk&.call(b64.unpack1('m')) if b64.is_a?(String) && !b64.empty?
        when 'response.audio.done'
          @on_audio_completed&.call
        when 'error'
          @on_error&.call(ErrorEventArgs.new(code: ErrorCode::SERVER_ERROR,
                                             server_error_code: root.dig('error', 'code'),
                                             server_error_message: root.dig('error', 'message'),
                                             task_id: session_id))
        else
          @on_raw_event&.call(type, root)
        end
      end
    end
  end
end
