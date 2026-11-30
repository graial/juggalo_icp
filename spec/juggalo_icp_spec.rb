# frozen_string_literal: true

# The adapter on MRI, with no canister: the gateway's record in, a Rack env and
# the gateway's response record out. What only a real gateway can show
# (PocketIC's, then a local network's) is played by ruby_wasm_builder's
# Challenges.

RSpec.describe JuggaloIcp do
  # A gateway request record as the canister receives it.
  def req(method: "GET", url: "/", headers: [["host", "aaaaa-aa.icp0.io"]], body: "".b)
    { method: method, url: url, headers: headers, body: body.b }
  end

  # The parts of the env an app sees, played through the update as the
  # gateway would after an upgrade. rack.input is shown as what it reads.
  def seen(request, *keys)
    got = nil
    app = lambda do |env|
      got = keys.map { |k| k == "rack.input" ? env[k].read : env[k] }
      [200, {}, []]
    end
    described_class.update(app, request)
    got
  end

  it "names no standard library, no C extension and no Encoding constant" do
    source = File.read(File.expand_path("../lib/juggalo_icp.rb", __dir__))
    expect(source.lines.grep(/^\s*require /)).to be_empty
    expect(source.lines.reject { |l| l.strip.start_with?("#") }.join).not_to include("Encoding")
  end

  describe "CONTENT_LENGTH, from the body's bytes" do
    it "is set when the client sent no content-length (the Rails quickstart's POST)" do
      r = req(method: "POST", url: "/books", headers: [["host", "x.localhost:8000"], ["content-type", "application/json"]],
              body: '{"a":1}')
      expect(seen(r, "CONTENT_LENGTH", "rack.input")).to eq(["7", '{"a":1}'])
    end

    it "overrides a content-length that disagrees with the body" do
      r = req(method: "POST", headers: [["content-length", "99"]], body: '{"a":1}')
      expect(seen(r, "CONTENT_LENGTH")).to eq(["7"])
    end

    it "counts bytes, not characters" do
      r = req(method: "POST", body: "é")
      expect(seen(r, "CONTENT_LENGTH")).to eq(["2"])
    end

    it "is unset for an empty body, even when the client sent one" do
      env = described_class.env(req(method: "POST", headers: [["content-length", "5"]]))
      expect(env).not_to have_key("CONTENT_LENGTH")
      expect(env).not_to have_key("HTTP_CONTENT_LENGTH")
    end
  end

  describe "REMOTE_ADDR" do
    it "is 0.0.0.0, since no client address reaches a canister" do
      expect(described_class.env(req)["REMOTE_ADDR"]).to eq("0.0.0.0")
    end

    it "is not taken from a client's address headers, which pass on unchanged" do
      env = described_class.env(req(headers: [["host", "a.icp0.io"], ["x-forwarded-for", "6.6.6.6"],
                                              ["x-real-ip", "6.6.6.7"]]))
      expect(env.values_at("REMOTE_ADDR", "HTTP_X_FORWARDED_FOR", "HTTP_X_REAL_IP"))
        .to eq(%w[0.0.0.0 6.6.6.6 6.6.6.7])
    end
  end

  describe "rack.url_scheme, SERVER_NAME and SERVER_PORT, from host alone" do
    {
      "aaaaa-aa.icp0.io" => ["https", "aaaaa-aa.icp0.io", "443"],
      "aaaaa-aa.raw.icp0.io" => ["https", "aaaaa-aa.raw.icp0.io", "443"],
      "shop.example:8443" => ["https", "shop.example", "443"],
      "aaaaa-aa.localhost:8000" => ["http", "aaaaa-aa.localhost", "8000"],
      "aaaaa-aa.raw.localhost:8000" => ["http", "aaaaa-aa.raw.localhost", "8000"],
      "AAAAA-AA.LOCALHOST:4943" => ["http", "AAAAA-AA.LOCALHOST", "4943"],
      "localhost" => ["http", "localhost", "80"],
      "127.0.0.1:8000" => ["http", "127.0.0.1", "8000"],
      "[::1]:8000" => ["http", "[::1]", "8000"],
      "[2001:db8::1]" => ["https", "[2001:db8::1]", "443"],
      "example.org:" => ["https", "example.org", "443"],
      "example.org:abc" => ["https", "example.org", "443"],
      "notlocalhost:8000" => ["https", "notlocalhost", "443"]
    }.each do |host, (scheme, name, port)|
      it "reads #{host.inspect} as #{scheme}://#{name}:#{port}" do
        env = described_class.env(req(headers: [["host", host]]))
        expect(env.values_at("rack.url_scheme", "SERVER_NAME", "SERVER_PORT")).to eq([scheme, name, port])
      end
    end

    it "is https on 443 with an empty SERVER_NAME when there is no host" do
      env = described_class.env(req(headers: []))
      expect(env.values_at("rack.url_scheme", "SERVER_NAME", "SERVER_PORT")).to eq(["https", "", "443"])
    end

    it "ignores x-forwarded-proto and x-forwarded-port, which only the client could have written" do
      env = described_class.env(req(headers: [["host", "a.icp0.io"], ["x-forwarded-proto", "http"],
                                              ["x-forwarded-port", "80"]]))
      expect(env.values_at("rack.url_scheme", "SERVER_PORT")).to eq(%w[https 443])
      expect(env["HTTP_X_FORWARDED_PROTO"]).to eq("http")
    end
  end

  describe "the rest of the env" do
    it "splits path and query, names headers as Rack does, and joins a repeated one" do
      env = described_class.env(req(url: "/a/b?x=1&y=2",
                                    headers: [["host", "a.icp0.io"], ["Content-Type", "text/plain"],
                                              ["accept", "a"], ["accept", "b"]]))
      expect(env.values_at("REQUEST_METHOD", "SCRIPT_NAME", "PATH_INFO", "QUERY_STRING"))
        .to eq(["GET", "", "/a/b", "x=1&y=2"])
      expect(env.values_at("CONTENT_TYPE", "HTTP_ACCEPT", "HTTP_HOST")).to eq(["text/plain", "a, b", "a.icp0.io"])
    end

    it "gives / for an empty path" do
      expect(described_class.env(req(url: "?q=1")).values_at("PATH_INFO", "QUERY_STRING")).to eq(["/", "q=1"])
    end
  end

  describe "rack.input" do
    it "reads, gets, each and rewinds over the body's bytes" do
      input = described_class.input("one\ntwo")
      expect(input.gets).to eq("one\n")
      expect(input.read(2)).to eq("tw")
      expect(input.read).to eq("o")
      expect(input.read(1)).to be_nil
      input.rewind
      lines = []
      input.each { |l| lines << l }
      expect(lines).to eq(["one\n", "two"])
    end
  end

  describe "the Call Kind, env[\"ic.call\"]" do
    it "is query from .query and update from .update" do
      kinds = []
      app = lambda do |env|
        kinds << env["ic.call"]
        [200, {}, []]
      end
      described_class.query(app, req)
      described_class.update(app, req)
      expect(kinds).to eq(%w[query update])
    end

    it "is unset in an env built without one" do
      expect(described_class.env(req)).not_to have_key("ic.call")
    end
  end

  describe ".query" do
    it "answers a safe method, one header per value, the body closed" do
      body = ["he", "llo"]
      def body.close = @closed = true
      def body.closed? = @closed
      app = ->(_env) { [200, { "set-cookie" => "a=1\nb=2", "X-Thing" => ["x"] }, body] }
      res = described_class.query(app, req)
      expect(res).to eq(status_code: 200, headers: [%w[set-cookie a=1], %w[set-cookie b=2], %w[x-thing x]],
                        body: "hello", upgrade: nil)
      expect(body.closed?).to be(true)
    end

    it "upgrades an unsafe method without calling the app" do
      app = ->(_env) { raise "called" }
      expect(described_class.query(app, req(method: "POST"))).to eq(described_class.upgrade)
    end

    it "upgrades a GET whose app answers with x-ic-upgrade" do
      app = ->(_env) { [200, { "X-IC-Upgrade" => "1" }, []] }
      expect(described_class.query(app, req)[:upgrade]).to be(true)
    end
  end

  describe ".update" do
    it "answers whatever the method, and drops x-ic-upgrade" do
      app = ->(env) { [201, { "x-ic-upgrade" => "1", "location" => "/b/1" }, [env["REQUEST_METHOD"]]] }
      res = described_class.update(app, req(method: "POST"))
      expect(res).to eq(status_code: 201, headers: [%w[location /b/1]], body: "POST", upgrade: nil)
    end
  end
end
