# Copyright (c) Alibaba, Inc. and its affiliates.
# frozen_string_literal: true

module DashScope
  module Internal
    # 百炼推理通道（wss://…/api-ws/v1/inference）的 run-task / continue-task / finish-task
    # 任务协议封装。移植自 C#/PHP 版，方言与判错语义一致：
    #  - streaming：duplex（CosyVoice/Fun-ASR 边送边处理）或 out（Sambert 一次性交文本）；
    #  - 本端主动断连不得伪装成「服务端关闭」；故障每个连接只上报一次。
    class TaskProtocolConnection
      attr_reader :task_id
      attr_accessor :on_result_generated, :on_binary, :on_fault

      def initialize(url, api_key, workspace_id, connect_timeout)
        @url = url
        @api_key = api_key
        @workspace_id = workspace_id
        @connect_timeout = connect_timeout
        @task_id = SecureRandom.hex(16) # 32 位无连字符 UUID
        @started = false
        @finished = false
        @finish_sent = false
        @local_close = false
        @fault_reported = false
        @finished_payload = nil
        @fault = nil
        @ws = nil
      end

      def started? = @started
      def finished? = @finished

      # 建连并发送 run-task，等待 task-started。失败路径一律回收 socket，不留野 fd。
      def start(payload, start_timeout, streaming = 'duplex')
        ws = WebSocket.new
        ws.connect(@url, @api_key, @workspace_id, @connect_timeout)
        @ws = ws
        frame = { header: { action: 'run-task', task_id: @task_id, streaming: streaming }, payload: payload }
        ws.send_text(JSON.generate(frame))
        wait_until(-> { @started || !@fault.nil? }, start_timeout, ErrorCode::START_TIMEOUT,
                   "等待 task-started 超时（#{start_timeout}s），TaskId=#{@task_id}")
        raise @fault unless @started
      rescue Error => e
        close_quietly
        raise e
      end

      def send_text(frame)
        require_open.send_text(frame)
      end

      def send_binary(bytes)
        require_open.send_binary(bytes)
      end

      # 发送 finish-task 并等待 task-finished；重复调用复用同一次结果。
      # 一连接一任务：无 directive 的正常收尾在 task-finished 后即回收 socket
      # （服务端不主动断，不关就是 fd 泄漏——实测 3 次任务 +3 fd）；
      # directive='cancel'（cancel_keep_connection）语义是保连接，不关。
      def finish(input_directive, stop_timeout)
        unless @finish_sent
          @finish_sent = true
          input = input_directive ? { directive: input_directive } : {}
          frame = { header: { action: 'finish-task', task_id: @task_id, streaming: 'duplex' },
                    payload: { input: input } }
          require_open.send_text(JSON.generate(frame))
        end
        begin
          payload = await_finished(stop_timeout)
        rescue Error => e
          # task-failed / 断连：任务已死，回收；纯超时保留连接，允许再次 stop 续收。
          close_quietly if @fault
          raise e
        end
        close_quietly if input_directive.nil?
        payload
      end

      # 什么都不发，只等 task-finished（Sambert 单发方言：收尾由服务端驱动）。收完同样回收。
      def wait_finished(stop_timeout)
        begin
          payload = await_finished(stop_timeout)
        rescue Error => e
          close_quietly if @fault
          raise e
        end
        close_quietly
        payload
      end

      # 直接断开：不发协议帧。幂等。
      def cancel
        @local_close = true
        @fault ||= Error.new(ErrorCode::SOCKET_CLOSED, '任务已取消。', task_id: @task_id)
        @ws&.close
        @ws = nil
      end

      def dispose
        close_quietly
      end

      # 读一帧并分发；没有数据就返回。
      def pump(timeout = 0.05)
        return if @ws.nil?

        frame = @ws.read_message(timeout)
        return if frame.nil?

        if frame[:op] == WebSocket::OP_EOF
          handle_closed
          return
        end
        if frame[:op] == WebSocket::OP_BINARY
          @on_binary&.call(frame[:data])
          return
        end
        node = begin
          JSON.parse(frame[:data])
        rescue JSON::ParserError
          nil
        end
        return unless node.is_a?(Hash)

        event = node.dig('header', 'event')
        payload = node['payload']
        case event
        when 'task-started'
          @started = true
        when 'result-generated'
          @on_result_generated&.call(payload) if @started
        when 'task-finished'
          @finished = true
          @finished_payload = payload
        when 'task-failed'
          server_code = node.dig('header', 'error_code')
          server_msg = node.dig('header', 'error_message')
          @fault ||= Error.new(ErrorCode::SERVER_ERROR, "服务端任务失败: #{server_msg || '未知错误'}",
                               server_error_code: server_code, server_error_message: server_msg, task_id: @task_id)
          @started = false
          report_fault(@fault, server_code, server_msg)
        end
      end

      private

      # 本地静默关闭：不发协议帧、不报故障，仅回收 socket。幂等。
      def close_quietly
        @local_close = true
        @ws&.close
        @ws = nil
      end

      def await_finished(stop_timeout)
        wait_until(-> { @finished || !@fault.nil? }, stop_timeout, ErrorCode::STOP_TIMEOUT,
                   "等待 task-finished 超时（#{stop_timeout}s），TaskId=#{@task_id}")
        raise @fault unless @finished

        @finished_payload
      end

      def wait_until(pred, timeout, code, message)
        deadline = Time.now + timeout
        until pred.call
          if Time.now > deadline
            raise @fault if @fault

            raise Error.new(code, message, task_id: @task_id)
          end
          pump(0.05)
        end
      end

      def handle_closed
        return if @local_close || @finished

        @fault ||= Error.new(ErrorCode::SOCKET_CLOSED, "连接被服务端关闭，TaskId=#{@task_id}", task_id: @task_id)
        report_fault(@fault, nil, nil)
      end

      def report_fault(ex, server_code, server_msg)
        return if @fault_reported

        @fault_reported = true
        @on_fault&.call(ErrorEventArgs.new(
                          code: ex.code, server_error_code: server_code,
                          server_error_message: server_msg || ex.message,
                          task_id: @task_id, inner: ex
                        ))
      end

      def require_open
        if @ws.nil? || @ws.closed?
          raise @fault || Error.new(ErrorCode::STATE_INVALID, "连接未建立或已关闭，TaskId=#{@task_id}", task_id: @task_id)
        end

        @ws
      end
    end
  end
end
