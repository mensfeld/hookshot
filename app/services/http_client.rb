# frozen_string_literal: true

require "net/http"
require "timeout"
require "uri"

# HTTP client for making POST requests to target endpoints.
# Uses Net::HTTP from Ruby stdlib for minimal external dependencies.
class HttpClient
  # Result object containing response data from an HTTP request.
  Result = Data.define(:success?, :status_code, :body, :error)

  # Maximum response body size to store (10KB).
  MAX_RESPONSE_SIZE = 10_000

  # Maximum Location length kept in the redirect error message. The message shows in admin pages and MCP, and the
  # admin flash travels in the small session cookie.
  MAX_LOCATION_SIZE = 200

  # The userinfo, query and fragment of a Location. They can carry credentials, so the redirect error message keeps
  # only the scheme, host, port and path.
  LOCATION_PRIVATE_PARTS = %r{\A((?:[A-Za-z][A-Za-z0-9+.-]*:)?//)[^/?#@]*@|[?#].*\z}

  # Initializes a new HTTP client.
  # @param url [String] target URL to send requests to
  # @param timeout [Integer] limit in seconds for the whole request, from connecting to the last byte of the response
  #   (default: 30)
  def initialize(url:, timeout: 30)
    @uri = URI.parse(url)
    @timeout = timeout
  end

  # Sends a POST request with the given body and headers.
  # @param body [String] request body content
  # @param headers [Hash] request headers
  # @return [Result] result object with success status, code, body, and error
  def post(body:, headers: {})
    http = build_http
    request = build_request(body, headers)

    # Net::HTTP's own timeouts restart on every socket operation, so a slowly dripping target never reaches them.
    # The explicit class matters: without one, Timeout raises an exception that Net::HTTP does not rescue, and a
    # deadline during the TLS handshake leaves the socket open.
    response = Timeout.timeout(@timeout, Timeout::Error) { http.request(request) }
    status_code = response.code.to_i
    Result.new(
      success?: status_code.between?(200, 299),
      status_code: status_code,
      body: truncate_body(response.body),
      error: redirect_error(status_code, response["location"])
    )
  rescue Timeout::Error => e
    Result.new(success?: false, status_code: nil, body: nil, error: "Timeout: #{e.message}")
  rescue SocketError, Errno::ECONNREFUSED, Errno::EHOSTUNREACH => e
    Result.new(success?: false, status_code: nil, body: nil, error: "Connection error: #{e.message}")
  rescue StandardError => e
    Result.new(success?: false, status_code: nil, body: nil, error: e.message)
  end

  private

  # Builds and configures the Net::HTTP object.
  # @return [Net::HTTP] configured HTTP client
  def build_http
    http = Net::HTTP.new(@uri.host, @uri.port)
    http.use_ssl = @uri.scheme == "https"
    http.open_timeout = @timeout
    http.read_timeout = @timeout
    http.write_timeout = @timeout
    http.verify_mode = OpenSSL::SSL::VERIFY_PEER if http.use_ssl?
    http
  end

  # Builds the HTTP POST request with body and headers.
  # @param body [String] request body
  # @param headers [Hash] request headers
  # @return [Net::HTTP::Post] configured POST request
  def build_request(body, headers)
    request = Net::HTTP::Post.new(@uri.request_uri)
    headers.each { |k, v| request[k] = v.to_s }
    request.body = body
    request
  end

  # Truncates response body to maximum allowed size.
  # @param body [String, nil] response body
  # @return [String, nil] truncated body or nil
  def truncate_body(body)
    return nil if body.nil?
    body.truncate(MAX_RESPONSE_SIZE)
  end

  # Builds the error message for a redirect response. Redirects are not followed, so the message names the status
  # and, when usable, the sanitized Location.
  # @param status_code [Integer] the response status code
  # @param location [String, nil] the raw Location header value
  # @return [String, nil] the message for a 3xx response, nil for any other status
  def redirect_error(status_code, location)
    return nil unless status_code.between?(300, 399)

    target = public_location(location)
    return "redirect (3xx) not followed: #{status_code} (invalid Location)" if target.nil?
    return "redirect (3xx) not followed: #{status_code}" if target.empty?

    "redirect (3xx) not followed: #{status_code} #{target}"
  end

  # Sanitizes a Location header value for the redirect error message.
  # @param location [String, nil] the raw header value
  # @return [String, nil] the kept part, empty when there is nothing to show, nil when the value cannot be parsed
  def public_location(location)
    return "" if location.nil? || location.empty?

    begin
      URI.parse(location)
    rescue URI::Error
      return nil
    end

    location.gsub(LOCATION_PRIVATE_PARTS, '\1').truncate(MAX_LOCATION_SIZE)
  end
end
