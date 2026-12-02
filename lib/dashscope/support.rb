# Copyright (c) Alibaba, Inc. and its affiliates.
# frozen_string_literal: true

require 'uri'

module DashScope
  # SDK 错误码。与 C++ NUI SDK 的 240xxx 段保持一致语义（对齐 C#/PHP 版）。
  module ErrorCode
    SUCCESS = 0                       # 成功
    CONFIG_INVALID = 240_001        # 配置无效
    ILLEGAL_PARAM = 240_002         # 参数非法
    STATE_INVALID = 240_014         # 当前状态不允许该调用
    UPDATE_AUDIO_ERROR = 240_051    # 音频推送过快
    NETWORK_ERROR = 240_062         # 网络错误
    SOCKET_CLOSED = 240_069         # Socket 被关闭
    AUTH_FAILED = 240_070           # 鉴权失败
    HTTP_SEND_FAILED = 240_072      # HTTP 发送失败
    HTTP_RECEIVE_FAILED = 240_073   # HTTP 响应体为空
    HTTP_RESPONSE_INVALID = 240_074 # HTTP 响应非法
    HTTP_SERVER_ERROR = 240_075     # 服务端返回错误
    SERVER_ERROR = 240_080          # 百炼 task-failed / error 事件
    CONNECTION_TIMEOUT = 240_091    # 连接超时
    START_TIMEOUT = 240_092         # 等待 task-started / session.created 超时
    STOP_TIMEOUT = 240_093          # 等待 task-finished / session.finished 超时
  end

  # DashScope SDK 统一异常（对齐 C# DashScopeException）。
  class Error < StandardError
    attr_reader :code, :server_error_code, :server_error_message, :task_id, :request_id, :inner

    def initialize(code, message, server_error_code: nil, server_error_message: nil,
                   task_id: nil, request_id: nil, inner: nil)
      @code = code
      @server_error_code = server_error_code
      @server_error_message = server_error_message
      @task_id = task_id
      @request_id = request_id
      @inner = inner
      text = server_error_code ? "#{message} (server_error_code=#{server_error_code})" : message
      super(text)
    end
  end

  # 错误回调参数（on_failed 收到的对象）。
  ErrorEventArgs = Struct.new(:code, :server_error_code, :server_error_message, :task_id, :inner, keyword_init: true)

  # SDK 版本与客户端标识（x-dashscope-sdk-client 与其他语言 SDK 同形）。
  module Info
    VERSION = '1.2.0'
    SDK_CLIENT_HEADER = 'x-dashscope-sdk-client'

    module_function

    def sdk_client
      "ruby-sdk/#{VERSION}/audio"
    end

    def user_agent
      @user_agent ||= begin
        platform = RUBY_PLATFORM.include?('darwin') ? 'macos' : (RUBY_PLATFORM =~ /mswin|mingw/ ? 'windows' : 'linux')
        arch = `uname -m`.strip rescue 'unknown'
        "dashscope/nui-ruby;version/#{VERSION};platform/#{platform};framework/ruby#{RUBY_VERSION};arch/#{arch}"
      end
    end
  end

  # API Key 解析与地址校验。
  module Auth
    ENV_API_KEY = 'DASHSCOPE_API_KEY'

    module_function

    def resolve_api_key(api_key)
      key = (api_key.nil? || api_key.to_s.strip.empty?) ? ENV.fetch(ENV_API_KEY, '') : api_key.to_s
      raise Error.new(ErrorCode::ILLEGAL_PARAM,
                      "未提供 API Key：请传 api_key:，或配置环境变量 #{ENV_API_KEY}。") if key.strip.empty?

      key.strip
    end

    # 本 SDK 只实现百炼（DashScope）协议。护栏按「主机名精确匹配」判定——
    # 子串匹配会被 https://evil.example/dashscope、https://dashscope.aliyuncs.com.evil.example
    # 这类构造域骗过，把 Authorization 里的 Key 发给任意主机（已实测）。
    DASHSCOPE_HOSTS = %w[dashscope.aliyuncs.com dashscope-intl.aliyuncs.com].freeze

    def ensure_dashscope_url(url)
      host = begin
        URI.parse(url.to_s).host.to_s.downcase
      rescue URI::InvalidURIError
        ''
      end
      ok = DASHSCOPE_HOSTS.include?(host) || host.end_with?('.maas.aliyuncs.com')
      return if ok

      raise Error.new(ErrorCode::CONFIG_INVALID,
                      '本 SDK 仅支持百炼(DashScope)协议，不支持老 NLS 网关。' \
                      'url 主机需为 dashscope.aliyuncs.com / dashscope-intl.aliyuncs.com，' \
                      '或 {WorkspaceId}.{region}.maas.aliyuncs.com 形式的业务空间专属域名。')
    end
  end

  # 百炼模型名族判定与协议差异集中处（与 C#/PHP 版同一套命名规则）。
  module ModelRouting
    FINISH_WAIT = :finish_and_wait
    FINISH_WITHOUT_WAIT = :finish_without_wait
    CLOSE_ONLY = :close_only

    module_function

    # 基名 + 可选日期后缀（仅数字与短横线）精确匹配。
    def match_with_date(model, basis)
      return true if model == basis
      return false unless model.start_with?(basis) && model.length > basis.length + 1 && model[basis.length] == '-'

      tail = model[(basis.length + 1)..]
      !!(tail =~ /\A[0-9-]+\z/)
    end

    # qwen-audio-<版本>-<suffix>[-日期]，版本段为数字与点且以数字结尾。
    def match_qwen_audio(model, suffix)
      basis = try_qwen_audio_basis(model)
      !basis.nil? && match_with_date(model, "#{basis}-#{suffix}")
    end

    # qwen-audio 系列 + 作品变体（如 -realtime-plus）。
    def match_qwen_audio_variant(model, suffix)
      return true if match_qwen_audio(model, suffix)

      basis = try_qwen_audio_basis(model)
      return false if basis.nil?

      head = "#{basis}-#{suffix}"
      return false unless model.start_with?("#{head}-") && model.length > head.length + 1

      !!(model[(head.length + 1)..] =~ /\A[a-zA-Z0-9-]+\z/)
    end

    def fun_asr_realtime_model?(model) = match_with_date(model, 'fun-asr-realtime')

    # task 双工协议的实时听写模型族。
    def realtime_transcription_model?(model)
      fun_asr_realtime_model?(model) ||
        match_qwen_audio(model, 'asr-flash-streaming') ||
        match_qwen_audio(model, 'asr-flash-message')
    end

    # 异步两段式文件转写族（命名规则，不等于服务端有货）。
    def async_file_trans_model?(model)
      match_qwen_audio(model, 'asr-flash-filetrans') ||
        match_with_date(model, 'fun-asr') ||
        match_with_date(model, 'fun-asr-mtl')
    end

    # Flash 单次同步文件转写族。
    def flash_file_trans_model?(model)
      match_qwen_audio(model, 'asr-flash') || match_with_date(model, 'fun-asr-flash')
    end

    def cosyvoice_model?(model) = model.start_with?('cosyvoice-')

    def qwen_audio_tts_model?(model) = match_qwen_audio_variant(model, 'tts')

    # Sambert：同一条百炼通道，但 streaming=out 单发方言——文本必须随 run-task 一次交完，
    # 无 continue/finish，无 voice 参数（发音人=模型名）。按 duplex 方言硬调会得到
    # InvalidParameter: Request text is invalid!
    def sambert_model?(model) = model.start_with?('sambert-') && model.end_with?('-v1')

    def qwen_audio_realtime_model?(model) = match_qwen_audio_variant(model, 'realtime')

    # qwen-audio-*-live 全双工会话线（第三套事件方言，见 Qwen::Live）。
    def qwen_audio_live_model?(model) = match_qwen_audio_variant(model, 'live')

    def qwen_omni_realtime_model?(model)
      model.start_with?('qwen') && model.include?('-omni-') && (has_stage?(model, 'realtime') || has_stage?(model, 'latest'))
    end

    def qwen_asr_realtime_model?(model)
      match_with_date(model, 'qwen3-asr-flash-realtime') ||
        (model.start_with?('qwen') && model.include?('-asr-') && has_stage?(model, 'realtime'))
    end

    def qwen_live_translate_realtime_model?(model)
      %w[qwen3-livetranslate-flash-realtime qwen3.5-livetranslate-flash-realtime].any? { |b| match_with_date(model, b) } ||
        (model.start_with?('qwen') && model.include?('-livetranslate-') && has_stage?(model, 'realtime'))
    end

    # 按模型名推断 Realtime 会话收尾方式（实测各族服务端行为不同）。
    def realtime_finish_mode(model)
      return FINISH_WITHOUT_WAIT if qwen_audio_realtime_model?(model)
      return CLOSE_ONLY if qwen_omni_realtime_model?(model)

      FINISH_WAIT
    end

    def try_qwen_audio_basis(model)
      prefix = 'qwen-audio-'
      return nil unless model.start_with?(prefix)

      m = model[prefix.length..].match(/\A(\d+(?:\.\d+)*)(?=-)/)
      return nil if m.nil?

      prefix + m[1]
    end

    def has_stage?(model, stage)
      head = "-#{stage}"
      idx = model.index(head)
      while idx
        fin = idx + head.length
        return true if fin == model.length || model[fin] == '-'

        idx = model.index(head, fin)
      end
      false
    end
  end
end
