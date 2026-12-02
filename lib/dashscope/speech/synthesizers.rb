# Copyright (c) Alibaba, Inc. and its affiliates.
# frozen_string_literal: true

module DashScope
  module Speech
    # Qwen-Audio-TTS / CosyVoice 流式语音合成（WebSocket task 双工协议）。
    # 对应 C#/PHP 版 CosyVoiceSpeechSynthesizer。
    #
    #   tts = DashScope::Speech::CosyVoiceSpeechSynthesizer.new(
    #     model: 'qwen-audio-3.1-tts-flash', voice: 'longanfengyue_v3.1', format: 'wav')
    #   bytes = tts.synthesize(['今天天气不错。', '适合出门走走。'])
    class CosyVoiceSpeechSynthesizer
      SentenceEvent = Struct.new(:phase, :sentence_index, :original_text, :normalized_text,
                                 :billed_characters, :words, keyword_init: true)

      DEFAULTS = {
        url: 'wss://dashscope.aliyuncs.com/api-ws/v1/inference',
        model: 'qwen-audio-3.1-tts-flash',
        voice: 'longanfengyue_v3.1', # 音色与模型必须同代际：跨线服务端报 Engine error [411]/[418]
        format: 'pcm',
        sample_rate: 22_050,
        connect_timeout: 10.0,
        start_timeout: 10.0,
        stop_timeout: 10.0
      }.freeze

      attr_accessor :on_started, :on_audio, :on_sentence, :on_completed, :on_failed
      attr_reader :task_id, :options, :usage

      def initialize(api_key: nil, workspace_id: nil,
                     volume: nil, rate: nil, pitch: nil, bit_rate: nil, seed: nil,
                     enable_ssml: nil, word_timestamp_enabled: nil, language_hints: nil,
                     instruction: nil, enable_aigc_tag: nil, aigc_propagator: nil,
                     aigc_propagate_id: nil, hot_fix_json: nil, enable_markdown_filter: nil,
                     extra_parameters_json: nil, **rest)
        @options = DEFAULTS.merge(rest)
        Auth.ensure_dashscope_url(@options[:url])
        @conn = Internal::TaskProtocolConnection.new(
          @options[:url], Auth.resolve_api_key(api_key), workspace_id, @options[:connect_timeout]
        )
        @conn.on_binary = ->(bytes) { @on_audio&.call(bytes) }
        @conn.on_result_generated = ->(payload) { handle_sentence(payload) }
        @conn.on_fault = ->(args) { @on_failed&.call(args) }
        @task_id = @conn.task_id
        @state = :created
        @completed_raised = false
      end

      def start
        raise Error.new(ErrorCode::STATE_INVALID, "当前状态不允许 start（TaskId=#{@task_id}）") unless @state == :created

        @conn.start(self.class.build_run_task_payload(@options), @options[:start_timeout])
        @state = :started
        @on_started&.call
      end

      # 上送一段待合成文本（continue-task + payload.input.text）。
      def send_text(text)
        unless @state == :started
          raise Error.new(ErrorCode::STATE_INVALID, '合成任务未就绪（需 start 成功后、stop 之前送文本）')
        end

        @conn.send_text(JSON.generate(
                          header: { action: 'continue-task', task_id: @task_id, streaming: 'duplex' },
                          payload: { input: { text: text } }
                        ))
      end

      # 正常收尾：finish-task，等剩余音频下发完。重复调用安全且不重放事件。
      def stop
        unless %i[started stopping].include?(@state)
          raise Error.new(ErrorCode::STATE_INVALID, "当前状态不允许 stop（TaskId=#{@task_id}）")
        end

        @state = :stopping
        payload = @conn.finish(nil, @options[:stop_timeout])
        @usage = payload && payload['usage']
        raise_completed
      end

      # 取消当前句子但保留连接（finish-task + directive=cancel）。
      def cancel_keep_connection
        payload = @conn.finish('cancel', @options[:stop_timeout])
        @usage = payload && payload['usage']
        raise_completed
      end

      # 立即终止：直接断开，不发协议帧、不产生事件。幂等。
      def cancel
        @conn.cancel
        @state = :created
      end

      # 便捷方法：流式合成多段文本，块逐段回调音频分片；不传块则收集为返回值。
      # send_interval 为相邻分片推送间隔（秒）。
      def stream_audio(segments, send_interval: 0.2)
        collected = ''.b unless block_given?
        prev = @on_audio
        @on_audio = lambda do |bytes|
          if block_given?
            yield bytes
          else
            collected << bytes
          end
          prev&.call(bytes)
        end
        begin
          start
          segments.each do |seg|
            send_text(seg.to_s)
            sleep(send_interval) if send_interval.positive?
          end
          stop
        ensure
          dispose # 同 transcribe_pcm_file：正常路径 stop 已回收，异常路径这里兜底
          @on_audio = prev
        end
        collected
      end

      # 便捷方法：一次性合成多段文本，返回完整音频字节。
      def synthesize(segments, send_interval: 0.2, &blk)
        blk ? stream_audio(segments, send_interval: send_interval, &blk)
            : stream_audio(segments, send_interval: send_interval)
      end

      # 计费回执文本：qwen-audio-*-tts-* 按 token 计费（「字符 26，token 14+32=46」），
      # cosyvoice-* 按字符计费（「字符 13」）；无回执返回 nil。
      def usage_text
        self.class.format_usage(@usage)
      end

      def self.format_usage(usage)
        return nil unless usage.is_a?(Hash)

        s = usage.key?('characters') ? "字符 #{usage['characters']}" : nil
        if usage['input_tokens'] && usage['output_tokens'] && usage['total_tokens']
          s = "#{s}，token #{usage['input_tokens']}+#{usage['output_tokens']}=#{usage['total_tokens']}"
        end
        s
      end

      def dispose
        @conn.dispose
      end

      def self.build_run_task_payload(o)
        params = {
          text_type: 'PlainText', # 协议固定值
          voice: o[:voice],
          format: o[:format],
          sample_rate: o[:sample_rate],
          volume: (o[:volume] if o[:volume] && o[:volume] >= 0),
          rate: (o[:rate] if o[:rate] && o[:rate].positive?),
          pitch: (o[:pitch] if o[:pitch] && o[:pitch].positive?),
          bit_rate: (o[:bit_rate] if o[:bit_rate] && o[:bit_rate].positive?),
          seed: (o[:seed] if o[:seed] && o[:seed] >= 0),
          enable_ssml: o[:enable_ssml],
          word_timestamp_enabled: o[:word_timestamp_enabled],
          language_hints: (o[:language_hints] unless o[:language_hints].nil? || o[:language_hints].empty?),
          instruction: o[:instruction],
          enable_aigc_tag: o[:enable_aigc_tag],
          aigc_propagator: (o[:aigc_propagator] if o[:enable_aigc_tag] == true),
          aigc_propagate_id: (o[:aigc_propagate_id] if o[:enable_aigc_tag] == true),
          enable_markdown_filter: o[:enable_markdown_filter]
        }.compact
        if o[:hot_fix_json]
          hf = begin
            JSON.parse(o[:hot_fix_json])
          rescue JSON::ParserError
            nil
          end
          params[:hot_fix] = hf if hf.is_a?(Hash)
        end
        if o[:extra_parameters_json]
          extra = begin
            JSON.parse(o[:extra_parameters_json])
          rescue JSON::ParserError
            nil
          end
          params.merge!(extra) if extra.is_a?(Hash)
        end
        {
          task_group: 'audio',
          task: 'tts',
          function: 'SpeechSynthesizer',
          model: o[:model],
          input: {}, # duplex 方言：input 恒为空，文本走 continue-task
          parameters: params
        }
      end

      private

      def handle_sentence(payload)
        return unless @on_sentence

        output = payload && payload['output']
        return unless output.is_a?(Hash)

        phase = { 'sentence-begin' => 'begin', 'sentence-synthesis' => 'synthesis', 'sentence-end' => 'end' }[output['type']]
        return unless phase

        @on_sentence.call(SentenceEvent.new(
                            phase: phase,
                            sentence_index: output.dig('sentence', 'index').to_i,
                            original_text: output['original_text'],
                            normalized_text: output['normalized_text'],
                            billed_characters: (phase == 'end' ? payload.dig('usage', 'characters').to_i : nil),
                            words: output.dig('sentence', 'words')
                          ))
      end

      def raise_completed
        return if @completed_raised

        @completed_raised = true
        @on_completed&.call
      end
    end

    # Sambert 语音合成（同一条百炼通道，streaming=out 单发方言）。
    # 文本在 run-task 的 payload.input.text 一次交完；无 continue/finish，
    # 发音人 = 模型名（无 voice 参数）；仅支持华北2（北京）地域。
    class SambertSpeechSynthesizer
      TimestampEvent = Struct.new(:begin_time_ms, :end_time_ms, :words, :billed_characters, keyword_init: true)

      DEFAULTS = {
        url: 'wss://dashscope.aliyuncs.com/api-ws/v1/inference',
        model: 'sambert-zhichu-v1',
        format: 'wav',
        sample_rate: 16_000,
        connect_timeout: 10.0,
        start_timeout: 10.0,
        stop_timeout: 120.0 # 服务端送完音频自行收尾；长文本按约 4 字/秒估
      }.freeze

      attr_accessor :on_started, :on_audio, :on_timestamps, :on_completed, :on_failed
      attr_reader :options, :usage # task_id 由 def 提供（conn 懒建，属性会读到 nil）

      def initialize(api_key: nil, workspace_id: nil,
                     volume: nil, rate: nil, pitch: nil,
                     word_timestamp_enabled: nil, phoneme_timestamp_enabled: nil,
                     extra_parameters_json: nil, **rest)
        @options = DEFAULTS.merge(rest)
        Auth.ensure_dashscope_url(@options[:url])
        @state = :created
        @completed_raised = false
        @conn = nil
        @volume = volume
        @rate = rate
        @pitch = pitch
        @word_ts = word_timestamp_enabled
        @phoneme_ts = phoneme_timestamp_enabled
        @extra = extra_parameters_json
        @api_key = api_key
        @workspace_id = workspace_id
      end

      def task_id
        @conn&.task_id
      end

      # 建连并发送携带全文本的 run-task，等待 task-started。一个实例只跑一个任务。
      def start(text)
        raise Error.new(ErrorCode::ILLEGAL_PARAM, '待合成文本不能为空。') if text.to_s.strip.empty?
        unless @state == :created
          raise Error.new(ErrorCode::STATE_INVALID, '当前状态不允许 start：一个实例只跑一个任务，再合成请新建实例。')
        end

        conn = Internal::TaskProtocolConnection.new(
          @options[:url], Auth.resolve_api_key(@api_key), @workspace_id, @options[:connect_timeout]
        )
        conn.on_binary = ->(bytes) { @on_audio&.call(bytes) }
        conn.on_result_generated = lambda do |payload|
          next unless @on_timestamps

          s = payload && payload.dig('output', 'sentence') || {}
          @on_timestamps.call(TimestampEvent.new(
                                begin_time_ms: s['begin_time'], end_time_ms: s['end_time'],
                                words: s['words'], billed_characters: payload.dig('usage', 'characters')
                              ))
        end
        conn.on_fault = ->(args) { @on_failed&.call(args) }
        @conn = conn
        opts = @options.merge(volume: @volume, rate: @rate, pitch: @pitch,
                              word_timestamp_enabled: @word_ts, phoneme_timestamp_enabled: @phoneme_ts,
                              extra_parameters_json: @extra)
        begin
          conn.start(self.class.build_run_task_payload(opts, text), @options[:start_timeout], 'out')
        rescue StandardError
          @state = :created
          conn.dispose
          raise
        end
        @state = :started
        @on_started&.call
      end

      # 等服务端送完音频（task-finished）。经 synthesize/stream 调用时无需手动调。
      def wait_finished
        raise Error.new(ErrorCode::STATE_INVALID, '任务未启动（先 start）。') if @conn.nil?

        payload = @conn.wait_finished(@options[:stop_timeout])
        @usage = payload && payload['usage'] # Sambert 按字符计费：usage 只有 characters
        unless @completed_raised
          @completed_raised = true
          @on_completed&.call
        end
      end

      # 计费回执文本（Sambert 恒为「字符 N」）。
      def usage_text
        CosyVoiceSpeechSynthesizer.format_usage(@usage)
      end

      def cancel
        @conn&.cancel
      end

      # 便捷方法：一次提交整段文本；传块则逐块回调音频分片，否则返回完整字节。
      def synthesize(text)
        collected = ''.b unless block_given?
        prev = @on_audio
        @on_audio = lambda do |bytes|
          if block_given?
            yield bytes
          else
            collected << bytes
          end
          prev&.call(bytes)
        end
        begin
          start(text)
          wait_finished
        ensure
          @conn&.dispose
          @on_audio = prev
        end
        collected
      end

      def dispose
        @conn&.dispose
      end

      def self.build_run_task_payload(o, text)
        params = {
          text_type: 'PlainText',
          format: o[:format],
          sample_rate: o[:sample_rate],
          volume: (o[:volume] if o[:volume] && o[:volume] >= 0),
          rate: (o[:rate] if o[:rate] && o[:rate].positive?),
          pitch: (o[:pitch] if o[:pitch] && o[:pitch].positive?),
          word_timestamp_enabled: !!o[:word_timestamp_enabled],
          phoneme_timestamp_enabled: !!o[:phoneme_timestamp_enabled]
        }.compact
        if o[:extra_parameters_json]
          extra = begin
            JSON.parse(o[:extra_parameters_json])
          rescue JSON::ParserError
            nil
          end
          params.merge!(extra) if extra.is_a?(Hash)
        end
        {
          task_group: 'audio',
          task: 'tts',
          function: 'SpeechSynthesizer',
          model: o[:model],
          input: { text: text }, # Sambert 唯一允许的送文本位置
          parameters: params      # 注意：没有 voice
        }
      end
    end
  end
end
