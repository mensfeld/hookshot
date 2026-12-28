# frozen_string_literal: true

require "rails_helper"

RSpec.describe HttpClient do
  describe "#post" do
    let(:url) { "https://api.example.com/webhook" }
    let(:client) { described_class.new(url: url, timeout: 30) }
    let(:body) { '{"event": "test"}' }
    let(:headers) { { "Content-Type" => "application/json" } }

    context "with successful response" do
      before do
        stub_request(:post, url)
          .with(body: body, headers: headers)
          .to_return(status: 200, body: '{"status": "ok"}')
      end

      it "returns success result" do
        result = client.post(body: body, headers: headers)

        expect(result.success?).to be true
        expect(result.status_code).to eq(200)
        expect(result.body).to eq('{"status": "ok"}')
        expect(result.error).to be_nil
      end
    end

    context "with 4xx response" do
      before do
        stub_request(:post, url)
          .to_return(status: 400, body: '{"error": "Bad Request"}')
      end

      it "returns failure result" do
        result = client.post(body: body, headers: headers)

        expect(result.success?).to be false
        expect(result.status_code).to eq(400)
        expect(result.body).to eq('{"error": "Bad Request"}')
      end
    end

    context "with 5xx response" do
      before do
        stub_request(:post, url)
          .to_return(status: 500, body: '{"error": "Internal Server Error"}')
      end

      it "returns failure result" do
        result = client.post(body: body, headers: headers)

        expect(result.success?).to be false
        expect(result.status_code).to eq(500)
      end
    end

    context "with 3xx responses" do
      [ 300, 301, 302, 303, 304, 307, 308, 399 ].each do |status|
        it "returns a failure result naming the status and Location for #{status}" do
          stub_request(:post, url)
            .to_return(status: status, headers: { "Location" => "https://new.example.com/hook" })

          result = client.post(body: body, headers: headers)

          expect(result.success?).to be false
          expect(result.status_code).to eq(status)
          expect(result.error).to eq("redirect (3xx) not followed: #{status} https://new.example.com/hook")
        end
      end

      [ 299, 400 ].each do |status|
        it "returns no error for #{status}" do
          stub_request(:post, url)
            .to_return(status: status, headers: { "Location" => "https://new.example.com/hook" })

          result = client.post(body: body, headers: headers)

          expect(result.error).to be_nil
        end
      end
    end

    context "with a redirect Location" do
      before do
        stub_request(:post, url)
          .to_return(status: 302, headers: { "Location" => location })
      end

      context "when it is an absolute URL" do
        let(:location) { "https://new.example.com:8443/hook" }

        it "keeps the scheme, host, port and path" do
          result = client.post(body: body, headers: headers)

          expect(result.error).to eq("redirect (3xx) not followed: 302 https://new.example.com:8443/hook")
        end
      end

      context "when it is relative" do
        let(:location) { "/new/hook" }

        it "keeps it relative" do
          result = client.post(body: body, headers: headers)

          expect(result.error).to eq("redirect (3xx) not followed: 302 /new/hook")
        end
      end

      context "when it carries userinfo, query or fragment" do
        let(:location) { "https://user:pass@new.example.com/hook?token=abc#frag" }

        it "drops all three" do
          result = client.post(body: body, headers: headers)

          expect(result.error).to eq("redirect (3xx) not followed: 302 https://new.example.com/hook")
        end
      end

      context "when it is protocol-relative with userinfo" do
        let(:location) { "//user:pass@new.example.com/hook?token=abc" }

        it "drops the userinfo and the query, scheme-less host kept" do
          result = client.post(body: body, headers: headers)

          expect(result.error).to eq("redirect (3xx) not followed: 302 //new.example.com/hook")
        end
      end

      context "when it is empty" do
        let(:location) { "" }

        it "names only the status" do
          result = client.post(body: body, headers: headers)

          expect(result.error).to eq("redirect (3xx) not followed: 302")
        end
      end

      context "when nothing is left after dropping the query" do
        let(:location) { "?x=1" }

        it "names only the status" do
          result = client.post(body: body, headers: headers)

          expect(result.error).to eq("redirect (3xx) not followed: 302")
        end
      end

      context "when it is longer than 200 characters" do
        let(:location) { "https://new.example.com/" + ("x" * 300) }

        it "truncates it" do
          result = client.post(body: body, headers: headers)

          expect(result.error).to eq("redirect (3xx) not followed: 302 " + ("https://new.example.com/" + ("x" * 300)).truncate(200))
        end
      end

      context "when it cannot be parsed" do
        let(:location) { "http://a.example.com/x, http://b.example.com/y" }

        it "says the Location is invalid without echoing it" do
          result = client.post(body: body, headers: headers)

          expect(result.error).to eq("redirect (3xx) not followed: 302 (invalid Location)")
        end
      end
    end

    context "with a redirect without a Location header" do
      before do
        stub_request(:post, url)
          .to_return(status: 302)
      end

      it "names only the status" do
        result = client.post(body: body, headers: headers)

        expect(result.error).to eq("redirect (3xx) not followed: 302")
      end
    end

    context "with timeout" do
      before do
        stub_request(:post, url).to_timeout
      end

      it "returns failure result with timeout error" do
        result = client.post(body: body, headers: headers)

        expect(result.success?).to be false
        expect(result.status_code).to be_nil
        expect(result.error).to include("Timeout")
      end
    end

    context "with connection error" do
      before do
        stub_request(:post, url).to_raise(SocketError.new("Connection refused"))
      end

      it "returns failure result with connection error" do
        result = client.post(body: body, headers: headers)

        expect(result.success?).to be false
        expect(result.status_code).to be_nil
        expect(result.error).to include("Connection error")
      end
    end

    context "with very long response body" do
      before do
        long_body = "x" * 20_000
        stub_request(:post, url)
          .to_return(status: 200, body: long_body)
      end

      it "truncates the response body" do
        result = client.post(body: body, headers: headers)

        expect(result.body.length).to be <= 10_003 # 10000 + "..."
      end
    end

    context "with HTTP (non-SSL) URL" do
      let(:url) { "http://api.example.com/webhook" }

      before do
        stub_request(:post, url)
          .to_return(status: 200, body: '{"status": "ok"}')
      end

      it "works without SSL" do
        result = client.post(body: body, headers: headers)

        expect(result.success?).to be true
      end
    end

    context "with nil response body" do
      before do
        stub_request(:post, url)
          .to_return(status: 204, body: nil)
      end

      it "handles nil body gracefully" do
        result = client.post(body: body, headers: headers)

        expect(result.success?).to be true
        expect(result.body).to be_nil
      end
    end

    context "with a timeout longer than Net::HTTP's defaults" do
      let(:client) { described_class.new(url: url, timeout: 90) }

      before { stub_request(:post, url).to_return(status: 200) }

      it "lets each phase of the request use the whole timeout" do
        http = nil
        allow(Net::HTTP).to receive(:new).and_wrap_original { |original, *args| http = original.call(*args) }

        client.post(body: body, headers: headers)

        expect(http).to have_attributes(open_timeout: 90, read_timeout: 90, write_timeout: 90)
      end
    end

    context "with a real server" do
      let(:url) { "http://127.0.0.1:#{server.addr[1]}/" }
      let(:client) { described_class.new(url: url, timeout: 2) }
      let(:server) { TCPServer.new("127.0.0.1", 0) }
      # Ends when the client closes the connection
      let!(:server_thread) do
        Thread.new do
          socket = server.accept
          respond.call(socket)
          socket.read
        rescue Errno::EPIPE, Errno::ECONNRESET
          nil
        ensure
          socket&.close
        end
      end

      after do
        server_thread.kill.join
        server.close
      end

      shared_examples "a request over the time limit" do
        it "fails with a timeout error when the limit is reached and closes the connection" do
          started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          result = client.post(body: body, headers: headers)
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at

          expect(result).to have_attributes(success?: false, status_code: nil, body: nil, error: start_with("Timeout: "))
          expect(elapsed).to be_between(1.9, 3)
          expect(server_thread.join(2)).to eq(server_thread)
        end
      end

      context "when the target drips the response body" do
        let(:respond) do
          lambda do |socket|
            socket.write "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\n"
            6.times do
              sleep 1
              socket.write "x"
            end
          end
        end

        it_behaves_like "a request over the time limit"
      end

      context "when the target drips the response headers" do
        let(:respond) do
          lambda do |socket|
            socket.write "HTTP/1.1 200 OK\r\n"
            6.times do |index|
              sleep 1
              socket.write "X-Drip-#{index}: x\r\n"
            end
            socket.write "Content-Length: 0\r\n\r\n"
          end
        end

        it_behaves_like "a request over the time limit"
      end

      context "when the target goes silent after a part of the response" do
        let(:respond) do
          lambda do |socket|
            sleep 1.5
            socket.write "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nx"
          end
        end

        it_behaves_like "a request over the time limit"
      end

      context "when the target does not read the request" do
        let(:body) { "x" * 20_000_000 }
        let(:respond) { ->(_socket) { sleep 3 } }

        it_behaves_like "a request over the time limit"
      end

      context "when the target does not answer the TLS handshake" do
        let(:url) { "https://127.0.0.1:#{server.addr[1]}/" }
        let(:respond) { ->(_socket) { } }

        it_behaves_like "a request over the time limit"
      end

      context "when connecting takes a part of the limit and the target then stays silent" do
        let(:respond) { ->(_socket) { } }

        before do
          allow(TCPSocket).to receive(:open).and_wrap_original do |original, *args, **options|
            sleep 1.5
            original.call(*args, **options)
          end
        end

        it_behaves_like "a request over the time limit"
      end

      context "when the target drips a response that ends within the limit" do
        let(:respond) do
          lambda do |socket|
            socket.write "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\n"
            3.times do
              sleep 0.2
              socket.write "x"
            end
          end
        end

        it "returns the complete response" do
          result = client.post(body: body, headers: headers)

          expect(result).to have_attributes(success?: true, status_code: 200, body: "xxx", error: nil)
        end
      end

      context "when the target answers with a redirect whose Location has non-ASCII bytes" do
        let(:respond) do
          lambda do |socket|
            socket.write "HTTP/1.1 302 Found\r\nLocation: http://example.com/\xC3\xA9\r\nContent-Length: 0\r\n\r\n"
          end
        end

        it "fails without echoing the Location" do
          result = client.post(body: body, headers: headers)

          expect(result).to have_attributes(
            success?: false,
            status_code: 302,
            error: "redirect (3xx) not followed: 302 (invalid Location)"
          )
        end
      end
    end
  end
end
