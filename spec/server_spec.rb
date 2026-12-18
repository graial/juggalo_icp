# frozen_string_literal: true

require "tmpdir"
require "openssl"
require "stringio"
require_relative "../lib/juggalo_icp/server"

# The Server on MRI, with no canister: a rackup file in a temporary root.
RSpec.describe JuggaloIcp::Server do
  around do |example|
    Dir.mktmpdir("juggalo") do |root|
      @root = root
      example.run
    end
  end

  before do
    JuggaloIcp.handlers.clear
    @log = StringIO.new
    @stdout = $stdout
    $stdout = @log
  end

  after { $stdout = @stdout }

  def rackup(source, name = "config.ru") = File.write(File.join(@root, name), source)
  def logged = @log.string.lines.map(&:chomp)
  def req(method: "GET", url: "/", headers: [%w[host aaaaa-aa.icp0.io]]) = { method:, url:, headers:, body: "".b }

  def boot(settings: {}, root: @root, &block) = described_class.boot(root:, settings:, &block)

  HELLO = %(run ->(env) { [200, { "content-type" => "text/plain" }, ["hi \#{env['ic.call']} \#{env['HTTP_HOST']}"]] }\n)

  describe ".boot" do
    it "builds the app from config.ru, warms it up, and reports nil" do
      rackup(HELLO)
      seen = :unset
      server = boot { |error| seen = error }
      expect(server.state).to eq(:booted)
      expect(seen).to be_nil
      expect(server.query(req)[:body]).to eq("hi query aaaaa-aa.icp0.io")
      expect(logged).to include("juggalo warm-up GET / 200")
      expect(logged.grep(/\Ajuggalo boot (rack|app|warm_up|total) \d+\z/).size).to eq(4)
    end

    it "sends the Warm-up Request as a query to localhost" do
      rackup(%(run ->(env) { $warm = env.values_at("ic.call", "HTTP_HOST", "rack.url_scheme"); [200, {}, []] }\n))
      boot
      expect($warm).to eq(%w[query localhost http])
    end

    it "writes each log line in one write" do
      rackup(HELLO)
      writes = []
      allow(@log).to receive(:write) { |s| writes << s }
      boot
      expect(writes).to all(start_with("juggalo ").and(end_with("\n")))
      expect(writes.map { |w| w.count("\n") }.uniq).to eq([1])
    end

    it "with no root, answers 503 and refuses, and reports nil" do
      seen = :unset
      server = described_class.boot(root: nil) { |error| seen = error }
      expect(seen).to be_nil
      expect(server.query(req)).to include(status_code: 503, body: "nothing installed yet\n")
      expect(server.update(req)[:status_code]).to eq(503)
      expect { server.call(:visit) }.to raise_error(JuggaloIcp::Refused, "visit: nothing installed yet")
    end

    it "fails the boot when the rackup file raises, and answers 503 naming the error" do
      rackup(%(raise NameError, "uninitialized constant Nope\\nmore\"\n))
      seen = nil
      server = boot { |error| seen = error }
      expect(seen).to be_a(NameError)
      expect(server.state).to eq(:failed)
      body = server.query(req)[:body]
      expect(body).to eq("the Installed Application's boot failed: NameError: uninitialized constant Nope " \
                         "(see icp canister logs)\n")
      expect { server.call(:visit) }.to raise_error(JuggaloIcp::Refused, /\Avisit: the Installed Application's boot failed: NameError/)
      expect(logged).to include("juggalo boot failed: NameError: uninitialized constant Nope")
    end

    it "fails the boot on a missing rackup file, and on a syntax error" do
      expect(boot.state).to eq(:failed)
      rackup("run ->(env) {\n")
      expect(boot.error).to be_a(SyntaxError)
    end

    it "doesn't fail the boot when the Warm-up Request raises or answers 500" do
      rackup(%(run ->(env) { raise "boom" }\n))
      expect(boot.state).to eq(:booted)
      expect(logged).to include("juggalo warm-up GET / RuntimeError: boom")
      rackup(%(run ->(env) { [500, {}, []] }\n))
      seen = :unset
      expect(boot { |e| seen = e }.state).to eq(:booted)
      expect(seen).to be_nil
      expect(logged).to include("juggalo warm-up GET / 500")
    end

    it "rescues and logs a block that raises" do
      rackup(HELLO)
      expect { boot { raise ArgumentError, "bad" } }.not_to raise_error
      expect(logged).to include("juggalo boot: the block raised ArgumentError: bad")
    end
  end

  describe "settings" do
    it "takes string or symbol keys" do
      rackup(HELLO, "other.ru")
      expect(boot(settings: { "rackup" => "other.ru", warm_up: false }).state).to eq(:booted)
      expect(logged.grep(/warm-up/)).to be_empty
    end

    it "logs an unknown key and a wrong value, and uses the default" do
      rackup(HELLO)
      server = boot(settings: { "port" => 80, "warm_up" => 5 })
      expect(server.settings["warm_up"]).to eq("/")
      expect(logged).to include("juggalo settings: unknown key port, ignored",
                                'juggalo settings: warm_up 5 is not valid; using "/"')
    end

    it "takes nil for none" do
      rackup(HELLO)
      expect(boot(settings: nil).state).to eq(:booted)
    end
  end

  describe "a query refused randomness" do
    before { stub_const("IC::SecureRandomBlocked", Class.new(StandardError)) }

    it "upgrades itself when the refusal escapes the app" do
      rackup(%(run ->(env) { raise IC::SecureRandomBlocked, "no" }\n))
      server = boot(settings: { warm_up: false })
      expect(server.query(req(url: "/tok"))).to eq(JuggaloIcp.upgrade)
      expect(logged).to include("juggalo upgraded GET /tok: SecureRandomBlocked")
    end

    it "upgrades itself when Rails caught it and answered 500" do
      rackup(<<~RU)
        run ->(env) {
          begin
            begin
              raise IC::SecureRandomBlocked, "no"
            rescue => e
              raise ArgumentError, "wrapped"
            end
          rescue => e
            env["action_dispatch.exception"] = e
          end
          [500, {}, ["oops"]]
        }
      RU
      expect(boot(settings: { warm_up: false }).query(req)[:upgrade]).to be(true)
    end

    it "upgrades itself on OpenSSL's refusal, but not on its other errors" do
      rackup(<<~RU)
        run ->(env) {
          raise OpenSSL::PKey::PKeyError, env["PATH_INFO"] == "/q" ? "IC: refused in a query (ADR-0070)" : "bad key"
        }
      RU
      server = boot(settings: { warm_up: false })
      expect(server.query(req(url: "/q"))[:upgrade]).to be(true)
      expect { server.query(req(url: "/other")) }.to raise_error(OpenSSL::PKey::PKeyError, "bad key")
    end

    it "leaves other errors, and a plain 500, alone" do
      rackup(%(run ->(env) { env["PATH_INFO"] == "/500" ? [500, {}, ["x"]] : raise("boom") }\n))
      server = boot(settings: { warm_up: false })
      expect(server.query(req(url: "/500"))[:status_code]).to eq(500)
      expect { server.query(req) }.to raise_error(RuntimeError, "boom")
    end
  end

  describe "a query's other 500s" do
    RAILS_500 = <<~RU
      class Cleaner
        def clean(trace) = trace.select { |l| l.start_with?("app/") }
      end
      run ->(env) {
        begin
          raise ArgumentError, "undefined thing\nsecond line"
        rescue => e
          e.set_backtrace(["/gems/actionview/base.rb:1", "app/views/books/index.html.erb:3", "app/x.rb:1"])
          env["action_dispatch.exception"] = e
          env["action_dispatch.backtrace_cleaner"] = Cleaner.new
        end
        [500, {}, ["oops"]]
      }
    RU

    it "logs one line: the class, the message's first line and the first app frame" do
      rackup(RAILS_500)
      res = boot(settings: { warm_up: false }).query(req(url: "/books"))
      expect(res[:status_code]).to eq(500)
      expect(logged.last).to eq("juggalo query GET /books: 500 ArgumentError: undefined thing (app/views/books/index.html.erb:3)")
    end

    it "logs nothing for a 500 the app didn't record an error for, nor for one an update answered" do
      rackup(%(run ->(env) { [500, {}, ["x"]] }\n), "plain.ru")
      boot(settings: { warm_up: false, rackup: "plain.ru" }).query(req)
      rackup(RAILS_500)
      boot(settings: { warm_up: false }).update(req(method: "POST"))
      expect(logged.grep(/juggalo query/)).to be_empty
    end

    it "logs only the upgrade for a refusal" do
      stub_const("IC::SecureRandomBlocked", Class.new(StandardError))
      rackup(%(run ->(env) { env["action_dispatch.exception"] = IC::SecureRandomBlocked.new("no"); [500, {}, []] }\n))
      boot(settings: { warm_up: false }).query(req(url: "/books/new"))
      expect(logged.grep(/juggalo (query|upgraded)/)).to eq(["juggalo upgraded GET /books/new: SecureRandomBlocked"])
    end
  end

  describe JuggaloIcp::QuietQueryTraces do
    it "lowers Rails' trace level to DEBUG in a query, and leaves an update's alone" do
      seen = {}
      app = described_class.new(->(env) { seen[env["ic.call"]] = env[described_class::KEY]; [200, {}, []] })
      app.call({ "ic.call" => "query", described_class::KEY => 4 })
      app.call({ "ic.call" => "update", described_class::KEY => 4 })
      expect(seen).to eq("query" => 0, "update" => 4)
    end
  end

  describe "an update refused randomness, before the canister has reseeded" do
    before { stub_const("IC::SecureRandomBlocked", Class.new(StandardError)) }

    def not_yet_seeded
      { status_code: 503,
        headers: [["content-type", "text/plain; charset=utf-8"], %w[retry-after 1], %w[cache-control no-store]],
        body: "the canister has just restarted; try again in a second\n".b, upgrade: nil }
    end

    it "answers 503 with Retry-After: 1 when the refusal escapes the app, and logs it" do
      rackup(%(run ->(env) { raise IC::SecureRandomBlocked, "no" }\n))
      server = boot(settings: { warm_up: false })
      expect(server.update(req(method: "POST", url: "/visit"))).to eq(not_yet_seeded)
      expect(logged).to include("juggalo not yet seeded POST /visit: 503, Retry-After 1")
    end

    it "answers the same when Rails caught it, wrapped, and answered 500" do
      rackup(<<~RU)
        run ->(env) {
          begin
            begin
              raise IC::SecureRandomBlocked, "no"
            rescue => e
              raise ArgumentError, "wrapped"
            end
          rescue => e
            env["action_dispatch.exception"] = e
          end
          [500, {}, ["oops"]]
        }
      RU
      expect(boot(settings: { warm_up: false }).update(req(method: "POST"))).to eq(not_yet_seeded)
    end

    it "answers the same when Sinatra caught it" do
      rackup(%(run ->(env) { env["sinatra.error"] = IC::SecureRandomBlocked.new("no"); [500, {}, ["x"]] }\n))
      expect(boot(settings: { warm_up: false }).update(req(method: "POST"))[:status_code]).to eq(503)
    end

    it "answers the same for OpenSSL's refusal before the first raw_rand reply" do
      rackup(<<~RU)
        run ->(env) {
          error = OpenSSL::Cipher::CipherError.new(
            "IC: refused before the canister's first raw_rand reply after a boot; see IC.seeded? (ADR-0070)"
          )
          case env["PATH_INFO"]
          when "/raised" then raise error
          else
            begin
              begin
                raise error
              rescue => e
                raise ArgumentError, "wrapped"
              end
            rescue => e
              env["action_dispatch.exception"] = e
            end
            [500, {}, ["oops"]]
          end
        }
      RU
      server = boot(settings: { warm_up: false })
      expect(server.update(req(method: "POST", url: "/raised"))).to eq(not_yet_seeded)
      expect(server.update(req(method: "POST", url: "/books/1"))).to eq(not_yet_seeded)
      expect(logged).to include("juggalo not yet seeded POST /books/1: 503, Retry-After 1")
    end

    it "says how long it has waited, and asks for 30 seconds, once the boot is 30 seconds past (0.3.10)" do
      rackup(%(run ->(env) { raise IC::SecureRandomBlocked, "no" }\n))
      booted = Time.at(1_766_000_000)
      allow(Time).to receive(:now).and_return(booted)
      server = boot(settings: { warm_up: false })
      allow(Time).to receive(:now).and_return(booted + 29)
      expect(server.update(req(method: "POST", url: "/visit"))).to eq(not_yet_seeded)
      allow(Time).to receive(:now).and_return(booted + 780)
      expect(server.update(req(method: "POST", url: "/visit"))).to eq(
        status_code: 503,
        headers: [["content-type", "text/plain; charset=utf-8"], %w[retry-after 30], %w[cache-control no-store]],
        body: "the canister is still waiting for randomness from the IC, 780 seconds after it restarted; try again later\n".b,
        upgrade: nil
      )
      expect(logged).to include(
        "juggalo not yet seeded POST /visit: 503, Retry-After 30 (780s since the boot: the reseed's raw_rand isn't " \
        "getting through; a balance close to the freezing threshold refuses outgoing calls: check icp canister status, " \
        "and top up)"
      )
    end

    it "is a reply, so a write made before the draw is kept" do
      written = File.join(@root, "written")
      rackup(%(run ->(env) { File.write(#{written.inspect}, "x"); raise IC::SecureRandomBlocked, "no" }\n))
      expect(boot(settings: { warm_up: false }).update(req(method: "POST"))[:status_code]).to eq(503)
      expect(File.exist?(written)).to be(true)
    end

    it "lets other errors through to trap, and leaves a plain 500 and OpenSSL's errors alone" do
      rackup(<<~RU)
        run ->(env) {
          case env["PATH_INFO"]
          when "/500" then [500, {}, ["x"]]
          when "/ssl" then raise OpenSSL::PKey::PKeyError, "IC: refused in a query (ADR-0070)"
          else raise "boom"
          end
        }
      RU
      server = boot(settings: { warm_up: false })
      expect(server.update(req(method: "POST", url: "/500"))[:status_code]).to eq(500)
      expect { server.update(req(method: "POST", url: "/ssl")) }.to raise_error(OpenSSL::PKey::PKeyError)
      expect { server.update(req(method: "POST")) }.to raise_error(RuntimeError, "boom")
      expect(logged.grep(/not yet seeded/)).to be_empty
    end

    it "answers an update that draws nothing as before" do
      rackup(HELLO)
      expect(boot(settings: { warm_up: false }).update(req(method: "POST"))[:body]).to eq("hi update aaaaa-aa.icp0.io".b)
    end
  end

  describe "#call, the Declared Methods" do
    before { rackup(HELLO) }

    it "hands arguments to the Handler and its value back" do
      JuggaloIcp.handle(:add) { |a, b| a + b }
      expect(boot.call(:add, 2, 3)).to eq(5)
    end

    it "refuses a method with no Handler" do
      expect { boot.call(:visit) }
        .to raise_error(JuggaloIcp::Refused, "visit: the Installed Application registered no handler for it")
    end

    it "refuses through IC.refuse where there is one" do
      stub_const("IC", Module.new { def self.refuse(reason) = [:refused, reason] })
      expect(boot.call(:visit)).to eq([:refused, "visit: the Installed Application registered no handler for it"])
    end

    it "lets a Handler's own error through, to trap" do
      JuggaloIcp.handle(:visit) { raise KeyError, "x" }
      expect { boot.call(:visit) }.to raise_error(KeyError)
    end

    it "logs a second registration, and the last one answers" do
      JuggaloIcp.handle(:visit) { 1 }
      JuggaloIcp.handle("visit") { 2 }
      expect(boot.call(:visit)).to eq(2)
      expect(logged).to include("juggalo handler visit registered again; the last one answers")
    end
  end

  describe "JuggaloIcp.log" do
    it "ends each record with a newline on MRI" do
      JuggaloIcp.log("one")
      expect(@log.string).to eq("juggalo one\n")
    end

    it "writes no trailing newline on a canister, where the write is the record" do
      stub_const("RUBY_PLATFORM", "wasm32-wasi")
      expect($stdout).to receive(:write).with("juggalo one").once
      JuggaloIcp.log("one")
    end
  end

  describe "JuggaloIcp.block_random" do
    before do
      rackup(HELLO)
      stub_const("IC", Module.new { def self.time = 1_700_000_000_000_000_000 })
    end

    around do |example|
      saved = ENV.to_h.slice("BLOCK_RANDOM_KEY", "MY_KEY")
      example.run
    ensure
      %w[BLOCK_RANDOM_KEY MY_KEY].each { |k| ENV.delete(k) }
      ENV.update(saved)
    end

    it "is HMAC-SHA256(key, time NUL material) as hex, from the key named in settings" do
      ENV["MY_KEY"] = "k" * 128
      boot(settings: { block_random_key: "MY_KEY" })
      expected = OpenSSL::HMAC.hexdigest("SHA256", "k" * 128, "1700000000000000000\0a\0001")
      expect(JuggaloIcp.block_random("a", 1)).to eq(expected)
    end

    describe "without OpenSSL, as on minimal" do
      real_hmac = OpenSSL::HMAC

      before do
        JuggaloIcp.instance_variable_set(:@hmac_states, nil)
        hide_const("OpenSSL::HMAC")
      end

      it "gives OpenSSL's value, and keeps the key's states from the boot" do
        ENV["BLOCK_RANDOM_KEY"] = "ab" * 64
        boot
        expect(JuggaloIcp.instance_variable_get(:@hmac_states)&.first).to eq("ab" * 64)
        expected = real_hmac.hexdigest("SHA256", "ab" * 64, "1700000000000000000\0x")
        expect(JuggaloIcp::SHA256).not_to receive(:hmac_states)
        expect(JuggaloIcp.block_random("x")).to eq(expected)
      end

      it "notices a changed key" do
        ENV["BLOCK_RANDOM_KEY"] = "first"
        boot
        JuggaloIcp.block_random("x")
        ENV["BLOCK_RANDOM_KEY"] = "second"
        expect(JuggaloIcp.block_random("x"))
          .to eq(real_hmac.hexdigest("SHA256", "second", "1700000000000000000\0x"))
      end
    end

    describe "with the builder's IC.hmac_sha256 (0.17.0 on)" do
      before do
        JuggaloIcp.instance_variable_set(:@hmac_states, nil)
        stub_const("IC", Module.new {
          def self.time = 1_700_000_000_000_000_000
          def self.hmac_sha256(key, message) = OpenSSL::HMAC.digest("SHA256", key, message)
        })
      end

      it "uses it ahead of OpenSSL and the plain-Ruby fallback, for the same value" do
        ENV["BLOCK_RANDOM_KEY"] = "cd" * 64
        boot
        expected = OpenSSL::HMAC.hexdigest("SHA256", "cd" * 64, "1700000000000000000\0y")
        expect(IC).to receive(:hmac_sha256).with("cd" * 64, "1700000000000000000\0y").and_call_original
        expect(OpenSSL::HMAC).not_to receive(:hexdigest)
        expect(JuggaloIcp::SHA256).not_to receive(:hmac_with)
        expect(JuggaloIcp.block_random("y")).to eq(expected)
      end

      it "keeps no key states at boot, even without OpenSSL" do
        hide_const("OpenSSL::HMAC")
        ENV["BLOCK_RANDOM_KEY"] = "cd" * 64
        expect(JuggaloIcp::SHA256).not_to receive(:hmac_states)
        boot
        expect(JuggaloIcp.instance_variable_get(:@hmac_states)).to be_nil
      end
    end

    it "raises naming the variable when there is no key" do
      boot
      expect { JuggaloIcp.block_random }.to raise_error(JuggaloIcp::NoBlockRandomKey, /ENV\["BLOCK_RANDOM_KEY"\]/)
    end
  end

  describe "JuggaloIcp::SHA256, the plain-Ruby fallback" do
    sha = JuggaloIcp::SHA256

    it "digests as OpenSSL does, across block boundaries" do
      [0, 1, 55, 56, 63, 64, 65, 119, 120, 1000].each do |n|
        m = (0...n).map { |i| (i * 7 % 256).chr }.join
        expect(sha.hexdigest(m)).to eq(OpenSSL::Digest::SHA256.hexdigest(m)), "length #{n}"
      end
    end

    it "gives RFC 4231's HMAC test vectors, including a key longer than a block" do
      expect(sha.hmac_hex("Jefe", "what do ya want for nothing?"))
        .to eq("5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")
      expect(sha.hmac_hex("\xaa".b * 131, "Test Using Larger Than Block-Size Key - Hash Key First"))
        .to eq("60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54")
    end

    it "agrees with OpenSSL::HMAC from kept states, for keys shorter than, equal to and longer than a block" do
      [3, 63, 64, 65, 128, 200].each do |klen|
        key = (0...klen).map { |i| ((i * 13) % 256).chr }.join
        states = sha.hmac_states(key)
        [0, 1, 55, 56, 64, 119, 200].each do |mlen|
          msg = "m" * mlen
          expect(sha.hmac_with(states, msg).unpack1("H*"))
            .to eq(OpenSSL::HMAC.hexdigest("SHA256", key, msg)), "key #{klen}, message #{mlen}"
        end
      end
    end

    it "agrees with OpenSSL::HMAC on a block_random-shaped message" do
      key = "0123456789abcdef" * 8
      msg = "1700000000000000000\0visit\0é"
      expect(sha.hmac_hex(key, msg)).to eq(OpenSSL::HMAC.hexdigest("SHA256", key, msg))
    end

    it "names no standard library and no Encoding constant" do
      source = File.read(File.expand_path("../lib/juggalo_icp/sha256.rb", __dir__))
      expect(source.lines.grep(/^\s*require/)).to be_empty
      expect(source.lines.reject { |l| l.strip.start_with?("#") }.join).not_to include("Encoding")
    end
  end
end
