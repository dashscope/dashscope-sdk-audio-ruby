# Copyright (c) Alibaba, Inc. and its affiliates.
# frozen_string_literal: true

module DashScope
  module Transcription
    # 百炼录音文件转写·异步两段式（HTTPS 提交 + 轮询 + 下载结果 JSON）。
    # fun-asr / paraformer* / qwen-audio-*-asr-flash-filetrans 一族。
    class FileTranscriber
      DEFAULTS = {
        url: 'https://dashscope.aliyuncs.com/api/v1/services/audio/asr/transcription',
        poll_interval: 0.5,
        completion_timeout: 600.0,
        http_timeout: 30.0
      }.freeze

      Request = Struct.new(:model, :file_urls, :channel_id, :vocabulary_id, :vocabulary, :language_hints,
                           :special_word_filter, :diarization_enabled, :speaker_count, :keep_dialect,
                           :context, :extra_parameters_json, keyword_init: true) do
        def initialize(**kw)
          kw = { model: 'qwen-audio-3.1-asr-flash-filetrans', file_urls: [] }.merge(kw)
          super(**kw)
        end
      end

      Submission = Struct.new(:request_id, :task_id, :task_status, :raw, keyword_init: true)
      Subtask = Struct.new(:file_url, :subtask_status, :transcription_url, :code, :message, keyword_init: true) do
        def succeeded? = subtask_status == 'SUCCEEDED'
      end
      Result = Struct.new(:request_id, :task_id, :task_status, :code, :message, :submit_time, :scheduled_time,
                          :end_time, :usage_duration_seconds, :results, :raw, keyword_init: true) do
        def terminal?
          %w[SUCCEEDED FAILED CANCELED UNKNOWN].include?(task_status)
        end
      end
      TranscriptionFile = Struct.new(:file_url, :properties, :transcripts, :raw, keyword_init: true) do
        def text(channel = 0)
          transcripts[channel] && transcripts[channel]['text'].to_s
        end
      end
      Output = Struct.new(:subtask, :file, keyword_init: true)

      attr_reader :options

      def initialize(api_key: nil, workspace_id: nil, **rest)
        @options = DEFAULTS.merge(rest)
        Auth.ensure_dashscope_url(@options[:url])
        @api_key = Auth.resolve_api_key(api_key)
        @workspace_id = workspace_id
        uri = URI.parse(@options[:url])
        @tasks_base = "#{uri.scheme}://#{uri.host}#{uri.port == uri.default_port ? '' : ":#{uri.port}"}/api/v1/tasks"
        @http = Internal::Http.new(@options[:http_timeout])
      end

      # 提交任务，立即返回 task_id。
      def submit(request)
        raise Error.new(ErrorCode::ILLEGAL_PARAM, '缺少 model。') if request.model.to_s.empty?
        raise Error.new(ErrorCode::ILLEGAL_PARAM, '缺少 file_urls。') if request.file_urls.nil? || request.file_urls.empty?
        if ModelRouting.flash_file_trans_model?(request.model)
          raise Error.new(ErrorCode::ILLEGAL_PARAM,
                          "模型 #{request.model} 属于 Flash 单次同步协议，请使用 FlashFileTranscriber。")
        end
        if ModelRouting.realtime_transcription_model?(request.model) && !ModelRouting.async_file_trans_model?(request.model)
          raise Error.new(ErrorCode::ILLEGAL_PARAM,
                          "模型 #{request.model} 只在实时语音识别（task 双工协议）上存在，不做录音文件转写：" \
                          '请把 model 换成 qwen-audio-<版本>-asr-flash-filetrans 或 fun-asr / paraformer-v2，' \
                          '边说边出字改用 FunAsrSpeechTranscriber。')
        end

        node = @http.request_json('POST', @options[:url], @api_key, @workspace_id,
                                  self.class.build_submit_body(request),
                                  { 'X-DashScope-Async' => 'enable' }) # 异步任务声明头，缺了就是同步调用
        task_id = node.dig('output', 'task_id')
        unless node['output'] && task_id.is_a?(String) && !task_id.empty?
          raise Error.new(ErrorCode::HTTP_RESPONSE_INVALID, '提交转写任务缺少 output.task_id',
                          request_id: node['request_id'])
        end

        Submission.new(request_id: node['request_id'].to_s, task_id: task_id,
                       task_status: node.dig('output', 'task_status'), raw: node)
      end

      # 单次查询任务状态。
      def query(task_id)
        node = @http.request_json('GET', "#{@tasks_base}/#{URI.encode_www_form_component(task_id)}",
                                  @api_key, @workspace_id)
        self.class.parse_query(node, task_id)
      end

      # 轮询直到任务终态；块参数为每次查询的 Result。
      def wait_completion(task_id, timeout: nil, poll_interval: nil)
        deadline = Time.now + (timeout || @options[:completion_timeout])
        interval = poll_interval || @options[:poll_interval]
        loop do
          result = query(task_id)
          yield result if block_given?
          return result if result.terminal?

          raise Error.new(ErrorCode::STOP_TIMEOUT, "等待任务终结超时，TaskId=#{task_id}", task_id: task_id) if Time.now + interval > deadline

          sleep(interval)
        end
      end

      # 下载并解析 transcription_url（预签名 OSS 地址，不带 Authorization）。
      def download(transcription_url)
        node = @http.request_json('GET', transcription_url, nil, nil)
        TranscriptionFile.new(file_url: node['file_url'].to_s, properties: node['properties'],
                              transcripts: node['transcripts'] || [], raw: node)
      end

      # 一站式：提交 → 轮询 → 下载全部成功子任务。
      def transcribe(request)
        submission = submit(request)
        result = wait_completion(submission.task_id) { |r| yield r if block_given? }
        unless result.task_status == 'SUCCEEDED'
          raise Error.new(ErrorCode::HTTP_SERVER_ERROR,
                          "转写任务未成功：#{result.task_status} #{result.message}",
                          server_error_code: result.code, server_error_message: result.message,
                          task_id: result.task_id)
        end

        outputs = []
        first_error = nil
        result.results.each do |subtask|
          if subtask.succeeded? && subtask.transcription_url
            outputs << Output.new(subtask: subtask, file: download(subtask.transcription_url))
          else
            first_error ||= Error.new(ErrorCode::HTTP_SERVER_ERROR,
                                      "子任务失败: #{subtask.message || subtask.code || subtask.subtask_status}",
                                      server_error_code: subtask.code, server_error_message: subtask.message,
                                      task_id: result.task_id)
          end
        end
        raise(first_error || Error.new(ErrorCode::HTTP_SERVER_ERROR, '任务成功但没有任何子任务结果。',
                                       task_id: result.task_id)) if outputs.empty?

        outputs
      end

      # 取消排队中的任务（仅 PENDING 可取消）。
      def cancel_task(task_id)
        @http.request_json('POST', "#{@tasks_base}/#{URI.encode_www_form_component(task_id)}/cancel",
                           @api_key, @workspace_id)
      end

      def self.build_submit_body(r)
        input = {
          file_urls: (r.file_urls unless r.file_urls.nil? || r.file_urls.empty?),
          context: r.context
        }.compact
        # parameters 恒输出：workspace 专属域名下缺失会导致识别阶段失败
        params = {
          channel_id: r.channel_id || [0],
          vocabulary_id: r.vocabulary_id,
          vocabulary: (r.vocabulary unless r.vocabulary.nil? || r.vocabulary.empty?),
          language_hints: (r.language_hints unless r.language_hints.nil? || r.language_hints.empty?),
          special_word_filter: r.special_word_filter,
          diarization_enabled: r.diarization_enabled,
          speaker_count: (r.speaker_count if r.speaker_count && r.speaker_count >= 2),
          keep_dialect: r.keep_dialect
        }.compact
        if r.extra_parameters_json
          extra = begin
            JSON.parse(r.extra_parameters_json)
          rescue JSON::ParserError
            nil
          end
          params.merge!(extra) if extra.is_a?(Hash)
        end
        JSON.generate({ model: r.model, input: input, parameters: params })
      end

      def self.parse_query(node, fallback_task_id)
        output = node['output']
        raise Error.new(ErrorCode::HTTP_SERVER_ERROR, "查询任务缺少 output 节点，TaskId=#{fallback_task_id}",
                        task_id: fallback_task_id) unless output.is_a?(Hash)

        results = (output['results'] || []).map do |item|
          Subtask.new(file_url: item['file_url'].to_s, subtask_status: item['subtask_status'],
                      transcription_url: item['transcription_url'], code: item['code'], message: item['message'])
        end
        Result.new(request_id: node['request_id'], task_id: output['task_id'] || fallback_task_id,
                   task_status: output['task_status'], code: output['code'], message: output['message'],
                   submit_time: output['submit_time'], scheduled_time: output['scheduled_time'],
                   end_time: output['end_time'], usage_duration_seconds: node.dig('usage', 'duration'),
                   results: results, raw: node)
      end
    end

    # 百炼录音文件转写·Flash（单次同步 HTTPS，可选 SSE 流式）。
    # 走 multimodal-generation 端点，报文形态与异步两段式不同，模型名不能互换。
    class FlashFileTranscriber
      DEFAULTS = {
        url: 'https://dashscope.aliyuncs.com/api/v1/services/aigc/multimodal-generation/generation',
        http_timeout: 120.0 # 同步等待整段识别完成
      }.freeze

      Request = Struct.new(:model, :audio, :format, :sample_rate, :vocabulary_id, :vocabulary,
                           :language_hints, :keep_dialect, :speaker_diarization_enabled, :context,
                           :extra_parameters_json, keyword_init: true) do
        def initialize(**kw)
          kw = { model: 'qwen-audio-3.1-asr-flash', audio: '', format: 'wav' }.merge(kw)
          super(**kw)
        end
      end

      Word = Struct.new(:begin_time_ms, :end_time_ms, :text, :punctuation, :fixed, keyword_init: true)
      Sentence = Struct.new(:sentence_id, :sentence_end, :begin_time_ms, :end_time_ms, :text, :channel_id,
                            :words, keyword_init: true)
      Result = Struct.new(:request_id, :text, :sentence, :usage_duration_seconds, :raw, keyword_init: true)

      attr_reader :options

      def initialize(api_key: nil, workspace_id: nil, **rest)
        @options = DEFAULTS.merge(rest)
        Auth.ensure_dashscope_url(@options[:url])
        @api_key = Auth.resolve_api_key(api_key)
        @workspace_id = workspace_id
        @http = Internal::Http.new(@options[:http_timeout])
      end

      # 单次同步转写，返回句终固化的最终结果。
      def transcribe(request)
        body = build_body(request)
        node = @http.request_json('POST', @options[:url], @api_key, @workspace_id, body,
                                  { 'X-DashScope-SSE' => 'disable' })
        output = node['output']
        s = output && output['sentence']
        unless s.is_a?(Hash) && s['sentence_end'] == true
          raise Error.new(ErrorCode::HTTP_SERVER_ERROR,
                          "Flash 转写未返回句终结果（sentence_end!=true）。原文: #{JSON.generate(node)[0, 256]}",
                          request_id: node['request_id'])
        end

        Result.new(request_id: node['request_id'].to_s, text: output['text'].to_s,
                   sentence: self.class.parse_sentence(s),
                   usage_duration_seconds: node.dig('usage', 'duration'), raw: node)
      end

      # SSE 流式转写：块参数为逐帧 Result（sentence_end=true 的帧为终态）。
      def transcribe_streaming(request, &blk)
        body = build_body(request)
        @http.each_sse(@options[:url], @api_key, @workspace_id, body,
                       { 'X-DashScope-SSE' => 'enable' }) do |node|
          output = node['output'] || {}
          s = output['sentence']
          next unless s.is_a?(Hash)

          blk&.call(Result.new(request_id: node['request_id'].to_s, text: output['text'].to_s,
                               sentence: self.class.parse_sentence(s),
                               usage_duration_seconds: node.dig('usage', 'duration'), raw: node))
        end
      end

      def self.parse_sentence(s)
        words = (s['words'] || []).map do |w|
          Word.new(begin_time_ms: w['begin_time'].to_i, end_time_ms: w['end_time'],
                   text: w['text'].to_s, punctuation: w['punctuation'].to_s, fixed: w['fixed'])
        end
        Sentence.new(sentence_id: s['sentence_id'].to_i, sentence_end: !!s['sentence_end'],
                     begin_time_ms: s['begin_time'].to_i, end_time_ms: s['end_time'],
                     text: s['text'].to_s, channel_id: s['channel_id'].to_i, words: words)
      end

      # URL/Data URI 原样透传；本地文件读盘转 Data URI；都不是就原样下发（由服务端报错）。
      def self.resolve_audio(r)
        audio = r.audio.to_s.strip
        return audio if audio.match?(%r{\A(https?://|data:)}i)
        return audio unless File.file?(audio)

        mime = "audio/#{r.format.to_s.empty? ? 'wav' : r.format}"
        "data:#{mime};base64,#{[File.binread(audio)].pack('m0')}"
      end

      private

      def build_body(r)
        raise Error.new(ErrorCode::ILLEGAL_PARAM, '缺少 model。') if r.model.to_s.empty?
        raise Error.new(ErrorCode::ILLEGAL_PARAM, '缺少 audio。') if r.audio.to_s.empty?
        unless ModelRouting.flash_file_trans_model?(r.model)
          hint = ModelRouting.realtime_transcription_model?(r.model) ?
                   '该名字只在实时语音识别（task 双工协议）上存在，请改用 FunAsrSpeechTranscriber。' :
                   '将走异步报文并必然失败；异步两段式请改用 FileTranscriber。'
          raise Error.new(ErrorCode::ILLEGAL_PARAM,
                          "模型 #{r.model} 命名不符合 Flash 规则（qwen-audio-<版本>-asr-flash[-日期] 或 fun-asr-flash[-日期]）；#{hint}")
        end

        messages = []
        # 上下文在前，含 input_audio 的 user 消息必须最后
        (r.context || []).each do |c|
          role = c[:role].to_s == 'assistant' ? 'assistant' : 'user'
          messages << { role: role,
                        content: [{ type: role == 'user' ? 'input_text' : 'text', text: c[:text].to_s }] }
        end
        messages << { role: 'user', content: [{ type: 'input_audio', input_audio: { data: self.class.resolve_audio(r) } }] }

        # parameters 恒输出（workspace 专属域名要求）
        params = {
          format: r.format,
          sample_rate: (r.sample_rate.to_s if r.sample_rate && r.sample_rate.positive?),
          vocabulary_id: r.vocabulary_id,
          vocabulary: (r.vocabulary unless r.vocabulary.nil? || r.vocabulary.empty?),
          language_hints: (r.language_hints unless r.language_hints.nil? || r.language_hints.empty?),
          keep_dialect: r.keep_dialect,
          speaker_diarization_enabled: r.speaker_diarization_enabled
        }.compact
        if r.extra_parameters_json
          extra = begin
            JSON.parse(r.extra_parameters_json)
          rescue JSON::ParserError
            nil
          end
          params.merge!(extra) if extra.is_a?(Hash)
        end
        JSON.generate({ model: r.model, input: { messages: messages }, parameters: params })
      end
    end
  end
end
