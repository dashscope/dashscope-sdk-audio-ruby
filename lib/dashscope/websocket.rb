# Copyright (c) Alibaba, Inc. and its affiliates.
# frozen_string_literal: true

require 'socket'
require 'openssl'
require 'securerandom'
require 'uri'
require 'json'

module DashScope
  module Internal
    # 纯 Ruby WebSocket 客户端（RFC 6455），零第三方依赖。
    # 阻塞 + 超时轮询：read_message(timeout) 到时间没帧返回 nil，由上层状态机 pump 驱动。
    class WebSocket
      OP_CONT = 0x0
      OP_TEXT = 0x1
      OP_BINARY = 0x2
      OP_CLOSE = 0x8
      OP_PING = 0x9
      OP_PONG = 0xA
      OP_EOF = -1

      # IO#timeout 到点异常：Ruby 3.2+ 抛 IO::TimeoutError，更早版本抛 Errno::ETIMEDOUT。
      TIMEOUT_ERRORS = (defined?(IO::TimeoutError) ? [Errno::ETIMEDOUT, IO::TimeoutError] : [Errno::ETIMEDOUT]).freeze

      def initialize
        @sock = nil
        @rbuf = +''
        @closed = false
        @frag_op = nil
        @frag_buf = nil
      end

      # 建立 TCP/TLS 连接并完成升级握手；鉴权头与 C#/PHP 版逐字段一致（bearer 全小写）。
      def connect(url, api_key, workspace_id, timeout_sec)
        uri = URI.parse(url)
        raise Error.new(ErrorCode::CONFIG_INVALID, "url 必须是 ws:// 或 wss://：#{url}") unless %w[ws wss].include?(uri.scheme)

        secure = uri.scheme == 'wss'
        host = uri.host
        port = uri.port || (secure ? 443 : 80)
        path = (uri.path.empty? ? '/' : uri.path) + (uri.query ? "?#{uri.query}" : '')

        tcp = Socket.tcp(host, port, connect_timeout: timeout_sec)
        # 握手全程（TLS 与 HTTP Upgrade 读）受 connect_timeout 约束，服务端不回包不会挂死。
        tcp.timeout = timeout_sec
        if secure
          ctx = OpenSSL::SSL::SSLContext.new
          ctx.verify_mode = OpenSSL::SSL::VERIFY_PEER
          # 仅验链不验主机名等于没验：任何受信 CA 签发的他域证书即可冒充网关（badssl 实测）。
          ctx.verify_hostname = true if ctx.respond_to?(:verify_hostname=)
          # Homebrew/macOS 版 Ruby 常不带系统信任库：默认路径之外再挂常见 CA bundle，
          # 也可用环境变量 SSL_CERT_FILE 显式指定。
          ctx.cert_store = OpenSSL::X509::Store.new.tap do |st|
            st.set_default_paths
            [ENV['SSL_CERT_FILE'],
             '/opt/homebrew/etc/ca-certificates/cert.pem',
             '/usr/local/etc/ca-certificates/cert.pem',
             '/etc/ssl/cert.pem'].compact.each do |f|
              begin
                st.add_file(f) if File.exist?(f)
              rescue OpenSSL::X509::StoreError
                nil
              end
            end
          end
          @sock = OpenSSL::SSL::SSLSocket.new(tcp, ctx)
          @sock.hostname = host
          @sock.timeout = timeout_sec
          begin
            @sock.connect
          rescue OpenSSL::SSL::SSLError, *TIMEOUT_ERRORS => e
            tcp.close
            raise Error.new(ErrorCode::CONNECTION_TIMEOUT, "TLS 握手失败: #{e.message}", inner: e)
          end
        else
          @sock = tcp
        end

        key = [SecureRandom.bytes(16)].pack('m0')
        headers = [
          "GET #{path} HTTP/1.1",
          "Host: #{host}",
          'Upgrade: websocket',
          'Connection: Upgrade',
          "Sec-WebSocket-Key: #{key}",
          'Sec-WebSocket-Version: 13',
          "Authorization: bearer #{api_key}",
          "user-agent: #{Info.user_agent}",
          "#{Info::SDK_CLIENT_HEADER}: #{Info.sdk_client}"
        ]
        headers << "X-DashScope-WorkSpace: #{workspace_id}" if workspace_id && !workspace_id.empty?
        begin
          write_all(headers.join("\r\n") + "\r\n\r\n")
          resp = +''
          until resp.include?("\r\n\r\n")
            chunk = @sock.gets("\n")
            raise Error.new(ErrorCode::NETWORK_ERROR, "WebSocket 握手被中断: #{resp[0, 120]}") if chunk.nil?

            resp << chunk
          end
          status = resp[/\AHTTP\/1\.[01] (\d{3})/, 1]&.to_i
          raise Error.new(ErrorCode::NETWORK_ERROR, "WebSocket 握手响应无法解析: #{resp.lines.first}") if status.nil?
          if status != 101
            code = (status == 401 || status == 403) ? ErrorCode::AUTH_FAILED : ErrorCode::NETWORK_ERROR
            raise Error.new(code, "WebSocket 握手失败: HTTP #{status}")
          end
          _head, extra = resp.split("\r\n\r\n", 2)
          @rbuf = extra.to_s
        rescue *TIMEOUT_ERRORS => e
          close
          raise Error.new(ErrorCode::CONNECTION_TIMEOUT, "WebSocket 握手读超时（#{timeout_sec}s）", inner: e)
        rescue Error => e
          close
          raise e
        ensure
          # 握手完成：解除读超时，恢复后续 read_message 的 select 超时语义与阻塞写行为。
          tcp.timeout = nil
          @sock.timeout = nil unless @sock.nil? || @sock.equal?(tcp)
        end
      end

      def send_text(text)
        write_all(FrameCodec.encode(OP_TEXT, text.b))
      end

      def send_binary(bytes)
        write_all(FrameCodec.encode(OP_BINARY, bytes.b))
      end

      # 取一条完整消息（自动续接分片、自动回 pong）。超时返回 nil；连接结束返回 EOF 帧。
      def read_message(timeout)
        return { op: OP_EOF, data: ''.b } if @sock.nil? || @closed

        deadline = Time.now + timeout
        loop do
          frame = FrameCodec.try_decode(@rbuf)
          if frame
            case frame[:op]
            when OP_PING
              write_all(FrameCodec.encode(OP_PONG, frame[:data]))
              next
            when OP_PONG
              next
            when OP_CLOSE
              @closed = true
              return { op: OP_EOF, data: ''.b }
            when OP_CONT
              @frag_buf << frame[:data]
              next unless frame[:fin]

              out = { op: @frag_op, data: @frag_buf }
              @frag_op = nil
              @frag_buf = nil
              return out
            else
              if frame[:fin]
                # 分片未完先来新数据帧（服务端违反 RFC）：丢弃残片，避免脏缓冲串进下一条消息。
                @frag_op = nil
                @frag_buf = nil
                return frame
              end

              @frag_op = frame[:op]
              @frag_buf = +frame[:data]
              next
            end
          end

          left = deadline - Time.now
          return nil if left <= 0

          ready = IO.select([@sock], nil, nil, left)
          return nil if ready.nil?

          begin
            chunk = @sock.read_nonblock(65_536)
          rescue IO::WaitReadable
            next
          rescue EOFError, Errno::ECONNRESET, Errno::EPIPE, OpenSSL::SSL::SSLError
            @closed = true
            return { op: OP_EOF, data: ''.b }
          end
          if chunk.nil? || chunk.empty?
            @closed = true
            return { op: OP_EOF, data: ''.b }
          end
          @rbuf << chunk.b
        end
      end

      def closed?
        @closed || @sock.nil?
      end

      # 尽力发 close 帧后断开；不抛异常。
      def close
        return if @sock.nil?

        begin
          write_all(FrameCodec.encode(OP_CLOSE, [1000].pack('n'))) unless @closed
        rescue StandardError
          nil
        end
        @closed = true
        begin
          @sock.close
        rescue StandardError
          nil
        end
        @sock = nil
      end

      def self.now
        Time.now.to_f
      end

      private

      def write_all(bytes)
        raise Error.new(ErrorCode::SOCKET_CLOSED, '连接已不可用，本帧未能发出') if @sock.nil? || @closed

        sent = 0
        n = bytes.bytesize
        while sent < n
          w = (@sock.is_a?(OpenSSL::SSL::SSLSocket) ? @sock.write(bytes[sent..]) : @sock.write(bytes.byteslice(sent, n - sent)))
          raise Error.new(ErrorCode::SOCKET_CLOSED, "连接已不可用，本帧未能发出（已写 #{sent}/#{n}）") if w.nil? || w.zero?

          sent += w
        end
      rescue Errno::EPIPE, Errno::ECONNRESET, IOError, OpenSSL::SSL::SSLError => e
        @closed = true
        raise Error.new(ErrorCode::SOCKET_CLOSED, "连接已不可用，本帧未能发出: #{e.message}", inner: e)
      end
    end

    # RFC6455 帧编解码（客户端→服务端一律掩码；服务端帧不带掩码，也容错带掩码的）。
    module FrameCodec
      module_function

      def encode(opcode, payload)
        head = [(0x80 | opcode)].pack('C')
        n = payload.bytesize
        len =
          if n < 126
            [0x80 | n].pack('C')
          elsif n < 65_536
            [0x80 | 126].pack('C') + [n].pack('n')
          else
            [0x80 | 127].pack('C') + [n].pack('Q>')
          end
        key = SecureRandom.bytes(4)
        masked = payload.each_byte.each_with_index.map { |b, i| b ^ key.getbyte(i % 4) }.pack('C*')
        (head + len + key + masked).b
      end

      # 从缓冲区取一帧；数据不完整返回 nil（不动缓冲）。
      def try_decode(buffer)
        len = buffer.bytesize
        return nil if len < 2

        b0 = buffer.getbyte(0)
        b1 = buffer.getbyte(1)
        fin = (b0 & 0x80).positive?
        op = b0 & 0x0F
        masked = (b1 & 0x80).positive?
        n = b1 & 0x7F
        off = 2
        if n == 126
          return nil if len < off + 2

          n = buffer.byteslice(off, 2).unpack1('n')
          off += 2
        elsif n == 127
          return nil if len < off + 8

          n = buffer.byteslice(off, 8).unpack1('Q>')
          off += 8
        end
        key = ''.b
        if masked
          return nil if len < off + 4

          key = buffer.byteslice(off, 4)
          off += 4
        end
        return nil if len < off + n

        payload = buffer.byteslice(off, n).to_s.b
        if masked && n.positive?
          payload = payload.each_byte.each_with_index.map { |b, i| b ^ key.getbyte(i % 4) }.pack('C*')
        end
        buffer.replace(buffer.byteslice(off + n, buffer.bytesize - off - n).to_s)
        { op: op, fin: fin, data: payload }
      end
    end
  end
end
