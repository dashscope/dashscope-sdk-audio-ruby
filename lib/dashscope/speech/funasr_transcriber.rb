# Copyright (c) Alibaba, Inc. and its affiliates.
# frozen_string_literal: true

module DashScope
  module Speech
    # Fun-ASR / Qwen-Audio-ASR / Paraformer 实时语音识别（WebSocket task 双工协议）。
    # 对应 C#/PHP 版 FunAsrSpeechTranscriber。
    #
    #   asr = DashScope::Speech::FunAsrSpeechTranscriber.new(model: 'fun-asr-realtime')
    #   asr.on_sentence_end { |s| puts s.text }
    #   asr.transcribe_pcm_file('speech_16k.pcm')
    class FunAsrSpeechTranscriber
      # 词级时间戳 / 句子结果的轻量结构（字段名对齐报文）。
      Word = Struct.new(:begin_time_ms, :end_time_ms, :text, :punctuation, :fixed, :speaker_id, keyword_init: true)
      Sentence = Struct.new(:sentence_id, :begin_time_ms, :end_time_ms, :text, :is_begin, :is_end,
                            :channel_id, :speaker_id, :words, :stash_text, keyword_init: true)

      DEFAULTS = {
        url: 'wss://dashscope.aliyuncs.com/api-ws/v1/inference',
        model: 'qwen-audio-3.1-asr-flash-streaming',
        format: 'pcm',
        sample_rate: 16_000,
        connect_timeout: 10.0,
        start_timeout: 10.0,
        stop_timeout: 30.0
      }.freeze

      attr_accessor :on_started, :on_sentence_begin, :on_partial_result, :on_sentence_end, :on_completed, :on_failed
      attr_reader :task_id, :options

      def initialize(api_key: nil, workspace_id: nil,
                     semantic_punctuation_enabled: nil, max_sentence_silence: nil,
                     multi_threshold_mode_enabled: nil, intermediate_result_enabled: nil,
                     disfluency_removal_enabled: nil, keep_dialect: nil, heartbeat: nil,
                     vocabulary_id: nil, vocabulary: nil, language_hints: nil,
                     speech_noise_threshold: nil, special_word_filter: nil,
                     extra_parameters_json: nil, **rest)
        @options = DEFAULTS.merge(rest)
        Auth.ensure_dashscope_url(@options[:url])
        @conn = Internal::TaskProtocolConnection.new(
          @options[:url], Auth.resolve_api_key(api_key), workspace_id, @options[:connect_timeout]
        )
        @conn.on_result_generated = ->(payload) { handle_result(payload) }
        @conn.on_fault = ->(args) { @on_failed&.call(args) }
        @task_id = @conn.task_id
        @state = :created
        @completed_raised = false
      end

      # 建连并发送 run-task，等待 task-started。
      def start
        raise Error.new(ErrorCode::STATE_INVALID, "当前状态不允许 start（TaskId=#{@task_id}）") unless @state == :created

        @conn.start(self.class.build_run_task_payload(@options), @options[:start_timeout])
        @state = :started
        @on_started&.call
      end

      # 上送一帧二进制音频（建议 20ms/帧：16k 单声道 16bit = 640 字节）。
      def send_audio(pcm)
        raise Error.new(ErrorCode::STATE_INVALID, '识别任务未就绪（需 start 成功后、stop 之前送音频）') unless @state == :started

        @conn.send_binary(pcm)
      end

      # 运行中经 continue-task 追加上下文（payload.input.context）。
      def send_context(context)
        @conn.send_text(JSON.generate(
                          header: { action: 'continue-task', task_id: @task_id, streaming: 'duplex' },
                          payload: { input: { context: context } }
                        ))
      end

      # 正常收尾：finish-task 并收取剩余句尾，直到 task-finished。重复调用安全。
      def stop
        unless %i[started stopping].include?(@state)
          raise Error.new(ErrorCode::STATE_INVALID, "当前状态不允许 stop（TaskId=#{@task_id}）")
        end

        @state = :stopping
        payload = @conn.finish(nil, @options[:stop_timeout])
        unless @completed_raised
          @completed_raised = true
          @on_completed&.call(payload && payload.dig('usage', 'duration'), payload)
        end
      end

      # 立即终止：不发 finish-task、丢弃在途结果。幂等。
      def cancel
        @conn.cancel
        @state = :created
      end

      def dispose
        @conn.dispose
      end

      # 便捷方法：整段 PCM 文件按帧送完并收尾，返回全部固化句子。
      def transcribe_pcm_file(path, frame_ms = 20, realtime: true)
        raise Error.new(ErrorCode::ILLEGAL_PARAM, "音频文件不存在：#{path}") unless File.file?(path)

        sentences = []
        prev = @on_sentence_end
        @on_sentence_end = lambda do |s, raw|
          sentences << s
          prev&.call(s, raw)
        end
        frame_bytes = [@options[:sample_rate] / 1000 * frame_ms * 2, 2].max
        begin
          start
          File.open(path, 'rb') do |f|
            until f.eof?
              frame = f.read(frame_bytes)
              break if frame.nil? || frame.empty?

              send_audio(frame)
              sleep(frame_ms / 1000.0) if realtime
            end
          end
          stop
        ensure
          dispose # stop 正常收尾时连接已回收；异常路径靠这里兜底，不留野 fd
          @on_sentence_end = prev
        end
        sentences
      end

      # 组 run-task payload（与 C#/PHP 版逐字段对齐；nil 一律不下发）。
      def self.build_run_task_payload(o)
        params = {
          format: o[:format],
          sample_rate: o[:sample_rate],
          semantic_punctuation_enabled: o[:semantic_punctuation_enabled],
          max_sentence_silence: o[:max_sentence_silence],
          multi_threshold_mode_enabled: o[:multi_threshold_mode_enabled],
          intermediate_result_enabled: o[:intermediate_result_enabled],
          disfluency_removal_enabled: o[:disfluency_removal_enabled],
          keep_dialect: o[:keep_dialect],
          heartbeat: o[:heartbeat],
          vocabulary_id: o[:vocabulary_id],
          vocabulary: (o[:vocabulary] unless o[:vocabulary].nil? || o[:vocabulary].empty?),
          language_hints: (o[:language_hints] unless o[:language_hints].nil? || o[:language_hints].empty?),
          speech_noise_threshold: ((o[:speech_noise_threshold] if o[:speech_noise_threshold] && o[:speech_noise_threshold] > -2)),
          special_word_filter: o[:special_word_filter]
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
          task: 'asr',
          function: 'recognition',
          model: o[:model],
          input: {},
          parameters: params
        }
      end

      private

      def handle_result(payload)
        output = payload && payload['output']
        return unless output

        s = output['sentence'].is_a?(Hash) ? output['sentence'] : (output['text'] ? output : nil)
        return unless s

        words = (s['words'] || []).map do |w|
          Word.new(begin_time_ms: w['begin_time'].to_i, end_time_ms: w['end_time'],
                   text: w['text'].to_s, punctuation: w['punctuation'].to_s,
                   fixed: w['fixed'], speaker_id: w['speaker_id']&.to_s)
        end
        sentence = Sentence.new(
          sentence_id: s['sentence_id'].to_i, begin_time_ms: s['begin_time'].to_i,
          end_time_ms: s['end_time'], text: s['text'].to_s,
          is_begin: !!s['sentence_begin'], is_end: !!s['sentence_end'],
          channel_id: s['channel_id'].to_i, speaker_id: s['speaker_id']&.to_s,
          words: words, stash_text: s.dig('stash', 'text')
        )
        if sentence.is_end
          @on_sentence_end&.call(sentence, payload)
        elsif sentence.is_begin
          @on_sentence_begin&.call(sentence, payload)
        else
          @on_partial_result&.call(sentence, payload)
        end
      end
    end
  end
end
