# juggalo_icp: serves a Rack app (anything answering call(env) with
# [status, headers, body]) from the IC HTTP gateway's two methods, in a Ruby
# canister packed by ruby_wasm_builder. Pure Ruby with no dependency, the same
# on the `minimal` and `full` Builds: it names no standard library, no C
# extension and no Encoding constant. rack.input is a small reader of its own
# unless the Application redefines JuggaloIcp.input (a StringIO, say).
#
# Taken from the builder's 0.7.0 Challenges (rack_adapter, roda_on_minimal),
# which keep their own copies; this gem moves on its own versions.
#
# A query can't keep a write, so http_request answers only the safe methods
# (GET, HEAD, OPTIONS) and asks the gateway to upgrade everything else to
# http_request_update. An app whose GET writes says so with the response
# header `x-ic-upgrade`, and the query upgrades that too; the header is never
# sent on.
#
# The env is built from what the gateway hands over and nothing it doesn't
# vouch for (0.2.0). CONTENT_LENGTH is the body's own size, never a client's
# header. REMOTE_ADDR is "0.0.0.0", since no client address reaches a
# canister. The scheme and port come from `host` alone: http on the port
# written there (80 if none) for localhost, *.localhost and loopback; https on
# 443 otherwise, since a public gateway listens there and nowhere else. A client's x-forwarded-* is passed
# on as HTTP_X_FORWARDED_* but never read, because the gateway's cache keys on
# authority, path and query only.
#
# env["ic.call"] says which of the gateway's methods is answering: "query"
# (http_request, whose writes and logs the IC throws away) or "update"
# (http_request_update). A query run in replicated mode (as `icp canister call`
# makes it), whose logs the IC keeps, still says "query": the module can't
# tell (0.3.0; 0.3.7 undoes 0.3.6's "query lines are kept").
#
# The Server, which boots an app from its rackup file and answers for it, is
# `require "juggalo_icp/server"`; this file stays the adapter alone.
require_relative "juggalo_icp/version"

module JuggaloIcp
  SAFE = %w[GET HEAD OPTIONS].freeze
  UPGRADE = "x-ic-upgrade"
  # No client address reaches a canister: a valid address, trusted by no proxy
  # list, that reads as unknown.
  REMOTE_ADDR = "0.0.0.0"
  LOOPBACK = %w[localhost 127.0.0.1 [::1]].freeze

  # rack.input over the body's bytes: what Rack 3 asks of an input stream.
  class Input
    def initialize(bytes)
      @bytes = bytes.b
      @pos = 0
    end

    def read(length = nil, buffer = nil)
      rest = @bytes.byteslice(@pos, @bytes.bytesize - @pos) || "".b
      chunk = length ? rest.byteslice(0, length) : rest
      @pos += chunk.bytesize
      return nil if length && length.positive? && chunk.empty?

      buffer ? buffer.replace(chunk) : chunk
    end

    def gets
      return nil if @pos >= @bytes.bytesize

      stop = @bytes.index("\n", @pos)
      line = @bytes.byteslice(@pos, (stop ? stop + 1 : @bytes.bytesize) - @pos)
      @pos += line.bytesize
      line
    end

    def each
      while (line = gets)
        yield line
      end
    end

    def rewind = @pos = 0
    def close = nil
  end

  module_function

  # rack.input over the body. An Application may redefine it (roda_on_minimal
  # gives a StringIO).
  def input(bytes) = Input.new(bytes)

  # The Rack env for a gateway record. `call` is the Call Kind, "query" or
  # "update" (env["ic.call"]); left out, the key isn't set.
  def env(req, call = nil)
    path, query = req[:url].split("?", 2)
    name, port = authority(header(req, "host").to_s)
    local = local?(name)
    scheme = local ? "http" : "https"
    body = req[:body]
    env = {
      "REQUEST_METHOD" => req[:method],
      "SCRIPT_NAME" => "",
      "PATH_INFO" => path.to_s.empty? ? "/" : path,
      "QUERY_STRING" => query.to_s,
      "SERVER_NAME" => name,
      "SERVER_PORT" => local ? port || "80" : "443",
      "SERVER_PROTOCOL" => "HTTP/1.1",
      "REMOTE_ADDR" => REMOTE_ADDR,
      "rack.url_scheme" => scheme,
      "rack.input" => input(body),
      "rack.errors" => $stderr
    }
    env["ic.call"] = call if call
    req[:headers].each do |hname, value|
      key = hname.upcase.tr("-", "_")
      next if key == "CONTENT_LENGTH" # the body's bytes say, below

      key = "HTTP_#{key}" unless key == "CONTENT_TYPE"
      env[key] = env.key?(key) ? "#{env[key]}, #{value}" : value
    end
    env["CONTENT_LENGTH"] = body.bytesize.to_s unless body.empty?
    env
  end

  # The name and the port (nil if none, or not digits) written in a `host`
  # header. An IPv6 address keeps its brackets.
  def authority(host)
    if host.start_with?("[")
      close = host.index("]") || (host.length - 1)
      name = host[0..close]
      rest = host[(close + 1)..].to_s
      port = rest.start_with?(":") ? rest[1..] : nil
    else
      name, port = host.split(":", 2)
    end
    port = nil unless port && !port.empty? && port.each_char.all? { |c| c >= "0" && c <= "9" }
    [name.to_s, port]
  end

  # A gateway on this machine (PocketIC's, or a local network's) speaks http.
  def local?(name)
    name = name.downcase
    LOOPBACK.include?(name) || name.end_with?(".localhost")
  end

  def header(req, name) = req[:headers].find { |n, _| n.downcase == name }&.last

  # The gateway's response record from a Rack response. A header's value may
  # be an Array, or lines joined by "\n" (Rack 3): one header each.
  def response(status, headers, body)
    pairs = headers.flat_map do |name, value|
      Array(value).flat_map { |v| v.to_s.split("\n") }.map { |v| [name.to_s.downcase, v] }
    end
    bytes = +"".b
    body.each { |part| bytes << part.b }
    { status_code: Integer(status), headers: pairs, body: bytes, upgrade: nil }
  ensure
    body.close if body.respond_to?(:close)
  end

  def upgrade = { status_code: 200, headers: [], body: "".b, upgrade: true }

  # http_request: the query.
  def query(app, req)
    return upgrade unless SAFE.include?(req[:method])

    status, headers, body = app.call(env(req, "query"))
    if headers.keys.any? { |k| k.to_s.downcase == UPGRADE }
      body.close if body.respond_to?(:close)
      return upgrade
    end
    response(status, headers, body)
  end

  # http_request_update: the update, after an upgrade.
  def update(app, req)
    status, headers, body = app.call(env(req, "update"))
    response(status, headers.reject { |k, _| k.to_s.downcase == UPGRADE }, body)
  end
end
