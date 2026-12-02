# Copyright (c) Alibaba, Inc. and its affiliates.
# frozen_string_literal: true

module DashScope
  module Internal
    # OpenAI Realtime 风格事件帧组包（每帧独立 event_id = 32 位 hex）。
    module QwenEventFrames
      module_function

      def simple(type)
        JSON.generate({ event_id: SecureRandom.hex(16), type: type })
      end

      def build(type, body = {})
        JSON.generate({ event_id: SecureRandom.hex(16), type: type }.merge(body))
      end

      # 从 response.done 的 response 对象提取可读收尾原因（形态不固定，合并成一行）。
      def failure_reason(response)
        return nil unless response.is_a?(Hash)

        parts = []
        add = lambda do |name, v|
          parts << "#{name}=#{v}" if v.is_a?(String) && !v.empty?
        end
        details = response['status_details']
        add.call('status_details', details) if details.is_a?(String)
        if details.is_a?(Hash)
          %w[type reason message].each { |k| add.call(k, details[k]) }
          inner = details['error']
          if inner.is_a?(Hash)
            add.call('error_code', inner['code'])
            add.call('error_message', inner['message'])
          end
        end
        err = response['error']
        if err.is_a?(Hash)
          add.call('error_code', err['code'])
          add.call('error_message', err['message'])
        end
        add.call('incomplete_reason', response.dig('incomplete_details', 'reason'))
        parts.empty? ? nil : parts.join('; ')
      end
    end

    # Qwen Realtime 通道（wss://…/api-ws/v1/realtime?model=…）。
    # 连接后等 session.created → 下发 session.update；收尾三态按模型族自动分流
    # （与 C#/PHP 版同源：全部来自真机实测）。
    class QwenRealtimeChannel
      attr_reader :session_id
      attr_accessor :on_server_event, :on_fault

      def initialize(url, api_key, workspace_id, connect_timeout)
        @url = url
        @api_key = api_key
        @workspace_id = workspace_id
        @connect_timeout = connect_timeout
        @created = false
        @session_finished = false
        @closed = false
        @local_close = false
        @finish_sent = false
        @fault_reported = false
        @fault = nil
        @ws = nil
      end

      def connect(session_update_frame, start_timeout)
        ws = WebSocket.new
        ws.connect(@url, @api_key, @workspace_id, @connect_timeout)
        @ws = ws

        begin
          deadline = Time.now + start_timeout
          until @created || @fault
            raise Error.new(ErrorCode::START_TIMEOUT, "等待 session.created 超时（#{start_timeout}s）: #{@url}") if Time.now > deadline

            pump(0.05)
          end
          raise @fault unless @created

          @ws.send_text(session_update_frame) if session_update_frame
        rescue Error => e
          close_now
          raise e
        end
      end

      def send_raw_event(frame)
        raise @fault || Error.new(ErrorCode::STATE_INVALID, '连接未建立或已关闭。', task_id: @session_id) if @ws.nil? || @ws.closed?

        @ws.send_text(frame)
      end

      # mode: :close_only / :finish_without_wait / :finish_and_wait
      def finish(finish_frame, mode, stop_timeout)
        return if @ws.nil? || @closed

        if mode != ModelRouting::CLOSE_ONLY && !@finish_sent
          @finish_sent = true
          begin
            @ws.send_text(finish_frame)
          rescue Error => e
            return if [ErrorCode::SOCKET_CLOSED, ErrorCode::NETWORK_ERROR].include?(e.code)
          end
        end
        return abort! if mode != ModelRouting::FINISH_WAIT

        deadline = Time.now + stop_timeout
        until @session_finished || @closed
          raise Error.new(ErrorCode::STOP_TIMEOUT,
                          "等待 session.finished 超时（#{stop_timeout}s），SessionId=#{@session_id}") if Time.now > deadline

          pump(0.05)
        end
        close_now if @session_finished
        # 已发 session.finish 后服务端用关连接代替回执：closed 即视为正常结束
      end

      def abort!
        @local_close = true
        @fault ||= Error.new(ErrorCode::SOCKET_CLOSED, '会话已取消。', task_id: @session_id)
        @ws&.close
        @ws = nil
      end
      alias close_now abort!

      def pump(timeout = 0.05)
        return if @ws.nil?

        frame = @ws.read_message(timeout)
        return if frame.nil?

        if frame[:op] == WebSocket::OP_EOF
          handle_closed
          return
        end
        node = begin
          JSON.parse(frame[:data])
        rescue JSON::ParserError
          nil
        end
        return unless node.is_a?(Hash)

        type = node['type']
        case type
        when 'session.created'
          @session_id = node.dig('session', 'id')
          @created = true
        when 'session.finished'
          @session_finished = true
        # live 方言（session.close）以 session.closed 为终态回执，且服务端不会立刻关连接。
        when 'session.closed'
          @session_finished = true
        when 'error'
          @fault ||= Error.new(ErrorCode::SERVER_ERROR,
                               "服务端错误: #{node.dig('error', 'message') || 'unknown'}",
                               server_error_code: node.dig('error', 'code'),
                               server_error_message: node.dig('error', 'message'),
                               task_id: @session_id)
        end
        @on_server_event&.call(type, node)
      end

      def closed?
        @closed
      end

      private

      def handle_closed
        @closed = true
        if @local_close || @finish_sent
          @session_finished = true
          return
        end
        @fault ||= Error.new(ErrorCode::SOCKET_CLOSED, '连接被服务端关闭。', task_id: @session_id)
        pending = !@created || !@session_finished
        return unless pending && !@fault_reported

        @fault_reported = true
        @on_fault&.call(ErrorEventArgs.new(code: @fault.code, server_error_message: @fault.message,
                                           task_id: @session_id, inner: @fault))
      end
    end
  end
end
