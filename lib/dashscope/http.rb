# Copyright (c) Alibaba, Inc. and its affiliates.
# frozen_string_literal: true

require 'net/http'

module DashScope
  module Internal
    # 百炼网关 HTTPS 封装（Net::HTTP，标准库零依赖）：转写两面的提交/轮询/取消/SSE。
    # HTTP 用大写 Bearer；下载服务端给出的预签名 URL 时 api_key 传 nil——
    # 不发 Authorization，避免把 Key 泄露给存储域（与 C#/PHP 版同边界）。
    class Http
      def initialize(timeout)
        @timeout = timeout
      end

      # 普通请求：返回解析后的 JSON（Hash）。
      def request_json(method, url, api_key, workspace_id, body = nil, extra_headers = {})
        uri = URI.parse(url)
        http = build_http(uri)
        req = build_request(method, uri, api_key, workspace_id, extra_headers)
        if body
          # Content-Type 只在有请求体时设置：OSS 预签名 v1 把它计入签名串，
          # GET 下载结果时多带这一个头就会 SignatureDoesNotMatch（真机定位）。
          req['Content-Type'] = 'application/json'
          req.body = body
        end
        res = http.request(req)
        raise self.class.from_http(res.code.to_i, res.body.to_s) if res.code.to_i >= 400
        if res.body.to_s.strip.empty?
          raise Error.new(ErrorCode::HTTP_RECEIVE_FAILED, "HTTP 响应体为空：#{method} #{url}")
        end

        node = begin
          JSON.parse(res.body)
        rescue JSON::ParserError
          nil
        end
        raise Error.new(ErrorCode::HTTP_RESPONSE_INVALID, "HTTP 响应不是合法 JSON: #{res.body[0, 256]}") unless node.is_a?(Hash)

        node
      end

      # SSE 流式请求：逐帧 yield 解析后的 JSON；event:error 时抛异常。
      def each_sse(url, api_key, workspace_id, body, extra_headers = {})
        uri = URI.parse(url)
        http = build_http(uri)
        http.read_timeout = @timeout
        req = build_request('POST', uri, api_key, workspace_id,
                            extra_headers.merge('Accept' => 'text/event-stream'))
        req['Content-Type'] = 'application/json'
        req.body = body
        http.request(req) do |res|
          raise self.class.from_http(res.code.to_i, '') if res.code.to_i >= 400

          event_type = nil
          data = nil
          res.read_body do |chunk|
            chunk.to_s.each_line do |line|
              line = line.chomp("\r").chomp("\n")
              if line.empty?
                if data
                  raise self.class.from_http(200, data) if event_type == 'error'

                  node = begin
                    JSON.parse(data)
                  rescue JSON::ParserError
                    nil
                  end
                  yield node if node.is_a?(Hash)
                end
                event_type = nil
                data = nil
              elsif line.start_with?('event:')
                event_type = line[6..].strip
              elsif line.start_with?('data:')
                data = line[5..].strip
              end
            end
          end
        end
      end

      # HTTP 层错误 → 异常。401/403 判鉴权失败，其余带服务端 code/message。
      def self.from_http(status, body)
        node = begin
          JSON.parse(body)
        rescue JSON::ParserError
          nil
        end
        node = {} unless node.is_a?(Hash)
        code = ErrorCode::HTTP_SERVER_ERROR
        code = ErrorCode::AUTH_FAILED if status == 401 || status == 403
        Error.new(code, "HTTP #{status}: #{node['message'] || body[0, 256]}",
                  server_error_code: node['code'], server_error_message: node['message'],
                  request_id: node['request_id'])
      end

      private

      def build_http(uri)
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = uri.scheme == 'https'
        http.open_timeout = @timeout
        http.read_timeout = @timeout
        http
      end

      def build_request(method, uri, api_key, workspace_id, extra_headers)
        klass = { 'GET' => Net::HTTP::Get, 'POST' => Net::HTTP::Post }[method]
        raise ArgumentError, "不支持的方法: #{method}" if klass.nil?

        req = klass.new(uri.request_uri)
        req['user-agent'] = Info.user_agent
        req[Info::SDK_CLIENT_HEADER] = Info.sdk_client
        req['Authorization'] = "Bearer #{api_key}" if api_key
        req['X-DashScope-WorkSpace'] = workspace_id if workspace_id && !workspace_id.empty?
        extra_headers.each { |k, v| req[k] = v }
        req
      end
    end
  end
end
