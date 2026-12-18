# frozen_string_literal: true

# juggalo_icp's Server: boots the Installed Application from its rackup file,
# answers the gateway's two methods for it, dispatches the canister's declared
# Candid methods to its Handlers, and offers it Block Randomness. Built on the
# adapter (`require "juggalo_icp"`) through its public methods only.
#
# It names no installer. app.rb's fence connects them:
#
#   SERVER = JuggaloIcp::Server.boot(root: ..., settings: ...) { |error| ... }
#   def http_request(req) = SERVER.query(req)
#   def http_request_update(req) = SERVER.update(req)
#   def visit(*args) = SERVER.call(:visit, *args)
#
# Nothing in the boot raises. Every line it logs is one $stdout.write that
# starts with "juggalo", so each is one canister log record. On a canister
# the record carries no newline of its own (one would show as an empty
# record after it); elsewhere it ends with one, so a terminal reads lines.
require_relative "../juggalo_icp"
require_relative "sha256"

module JuggaloIcp
  # Raised in place of IC.refuse where there is no IC (MRI, specs).
  class Refused < StandardError; end

  # JuggaloIcp.block_random found no key in ENV.
  class NoBlockRandomKey < StandardError; end

  @handlers = {}
  @block_random_key = "BLOCK_RANDOM_KEY"

  class << self
    attr_reader :handlers
    attr_accessor :block_random_key

    # Registers the Handler for a Declared Method. A second registration of a
    # name is logged and replaces the first.
    def handle(name, &handler)
      raise ArgumentError, "JuggaloIcp.handle(#{name.inspect}) needs a block" unless handler

      name = name.to_sym
      log("handler #{name} registered again; the last one answers") if @handlers.key?(name)
      @handlers[name] = handler
    end

    # Block Randomness: HMAC-SHA256(key, [block time, *material] joined by
    # NUL) as hex. The same block and material give the same value. For
    # shuffles and sampling in a query, never for secrets: node operators can
    # read the key, and a caller can try again next block.
    #
    # Computed by the first of: the builder's IC.hmac_sha256 (native, from
    # ruby_wasm_builder 0.17.0, on every Build), OpenSSL::HMAC, and the
    # plain-Ruby SHA256 from the key's kept states. All give the same value.
    def block_random(*material)
      name = @block_random_key
      key = ENV[name]
      if key.nil? || key.empty?
        raise NoBlockRandomKey, "JuggaloIcp.block_random: no key in ENV[#{name.inspect}] " \
                                "(the Server Settings' block_random_key names it)"
      end

      message = [block_time, *material].join("\0")
      return ::IC.hmac_sha256(key, message).unpack1("H*") if native_hmac?
      return ::OpenSSL::HMAC.hexdigest("SHA256", key, message) if defined?(::OpenSSL::HMAC)

      SHA256.hmac_with(hmac_states(key), message).unpack1("H*")
    end

    # The key's HMAC states, kept by the key itself so a changed key is
    # noticed. A query computes them and loses them; an update or the boot
    # (see Server#boot) keeps them.
    def hmac_states(key)
      cached = @hmac_states
      return cached[1] if cached && cached[0] == key

      states = SHA256.hmac_states(key)
      @hmac_states = [key.dup.freeze, states]
      states
    end

    # Whether the builder offers IC.hmac_sha256 (ruby_wasm_builder 0.17.0 on).
    def native_hmac? = defined?(::IC) && ::IC.respond_to?(:hmac_sha256)

    # The block's time in nanoseconds: IC.time on a canister, the wall clock
    # elsewhere.
    def block_time
      return ::IC.time if defined?(::IC) && ::IC.respond_to?(:time)

      Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
    end

    # One log record: one write, one line, starting "juggalo". No trailing
    # newline on a canister (wasm), where each write is already a record.
    def log(line)
      $stdout.write(RUBY_PLATFORM.include?("wasm") ? "juggalo #{line}" : "juggalo #{line}\n")
    rescue StandardError
      nil
    end
  end

  # A Rack middleware for Rails: in a query, Rails' DebugExceptions logs the
  # error it caught at DEBUG instead of its configured level (FATAL, or ERROR
  # from 7.1's defaults), so a refused query no longer costs a full trace in
  # the canister log. The Server logs one line for each instead (Server#query).
  # Rails merges its own level into the env before its stack runs, so this has
  # to be inside the stack:
  #
  #   config.middleware.insert_before ActionDispatch::DebugExceptions, JuggaloIcp::QuietQueryTraces
  #
  # A gateway query's log is thrown away anyway; this matters for a replicated
  # call to http_request (`icp canister call`), whose log is kept. Updates
  # are left alone: their traces are logged as the app configured.
  class QuietQueryTraces
    KEY = "action_dispatch.debug_exception_log_level"
    DEBUG = 0 # Logger::DEBUG, without requiring logger

    def initialize(app)
      @app = app
    end

    def call(env)
      env[KEY] = DEBUG if env["ic.call"] == "query"
      @app.call(env)
    end
  end

  class Server
    DEFAULTS = { "rackup" => "config.ru", "warm_up" => "/", "block_random_key" => "BLOCK_RANDOM_KEY" }.freeze
    LOGS = "see icp canister logs"
    # Where Rails and Sinatra keep an error they caught and answered 500 for.
    CAUGHT = %w[action_dispatch.exception sinatra.error].freeze
    NOT_YET_SEEDED = "the canister has just restarted; try again in a second"
    # Past this many seconds since the boot, "just restarted" is no longer
    # true (0.3.10): the reseed's raw_rand isn't getting through, most often
    # because the balance is too close to the freezing threshold for an
    # outgoing call. The 503 then says how long, and asks for 30 seconds.
    STARVED_AFTER = 30
    # On a canister this clock is the IC's instruction counter (read in
    # :nanosecond, the counter comes back as is); on MRI, CPU nanoseconds.
    CLOCK = defined?(Process::CLOCK_PROCESS_CPUTIME_ID) ? Process::CLOCK_PROCESS_CPUTIME_ID : Process::CLOCK_MONOTONIC

    # Boots the Installed Application under `root` and returns the Server.
    # `settings` (string or symbol keys) are the Server Settings. The block,
    # if given, gets nil or the error that failed the boot.
    def self.boot(root:, settings: {}, &finished)
      server = new(root, settings)
      server.send(:boot, &finished)
      server
    end

    attr_reader :root, :settings, :app, :error

    def initialize(root, settings)
      @root = root
      @settings = read_settings(settings)
      @app = nil
      @error = nil
      @state = :booting
    end

    # :empty (no root), :failed or :booted.
    def state = @state

    # http_request.
    def query(req)
      return unavailable unless @state == :booted

      seen = nil
      app = lambda do |env|
        seen = env
        @app.call(env)
      end
      begin
        res = JuggaloIcp.query(app, req)
      rescue StandardError => e
        refusal = query_refusal(e)
        raise unless refusal

        return upgraded(req, refusal)
      end
      if res[:status_code] >= 500 && seen
        refusal = CAUGHT.lazy.map { |k| query_refusal(seen[k]) }.find(&:itself)
        return upgraded(req, refusal) if refusal

        caught_in_query(req, res, seen)
      end
      res
    end

    # http_request_update. From the end of a boot until the canister's first
    # raw_rand reply, SecureRandom refuses in updates too (ruby_wasm_builder
    # 0.16.0), and so does OpenSSL on `full` (0.17.2); a request that draws
    # then is answered 503 with Retry-After: 1,
    # not a trap. It is a reply, so what the app wrote before it drew is kept.
    def update(req)
      return unavailable unless @state == :booted

      seen = nil
      app = lambda do |env|
        seen = env
        @app.call(env)
      end
      begin
        res = JuggaloIcp.update(app, req)
      rescue StandardError => e
        raise unless blocked?(e)

        return not_yet_seeded(req)
      end
      return not_yet_seeded(req) if res[:status_code] >= 500 && seen && CAUGHT.any? { |k| blocked?(seen[k]) }

      res
    end

    # A Declared Method: hands the call to the Handler registered for `name`,
    # or refuses saying why none can answer. A Handler's own error traps.
    def call(name, *args)
      name = name.to_sym
      return refuse("#{name}: #{unavailable_reason}") unless @state == :booted

      handler = JuggaloIcp.handlers[name]
      return refuse("#{name}: the Installed Application registered no handler for it") unless handler

      handler.call(*args)
    end

    private

    def boot(&finished)
      start = clock
      @booted_at = Time.now
      if @root.nil?
        @state = :empty
        JuggaloIcp.log("boot: no root, nothing installed yet")
      else
        load_app(start)
      end
      warm_up if @state == :booted
      keep_block_random_key
      JuggaloIcp.log("boot total #{clock - start}")
      report(finished) if finished
      self
    end

    def report(finished)
      finished.call(@error)
    rescue Exception => e # rubocop:disable Lint/RescueException
      JuggaloIcp.log("boot: the block raised #{first_line(e)}")
    end

    def load_app(start)
      mark = start
      require "rack"
      JuggaloIcp.log("boot rack #{clock - mark}")
      mark = clock
      built = ::Rack::Builder.parse_file(File.join(@root, @settings["rackup"]))
      @app = built.is_a?(Array) ? built.first : built
      JuggaloIcp.log("boot app #{clock - mark}")
      @state = :booted
    rescue Exception => e # rubocop:disable Lint/RescueException
      @error = e
      @app = nil
      @state = :failed
      JuggaloIcp.log("boot failed: #{first_line(e)}")
      Array(e.backtrace).first(5).each { |l| JuggaloIcp.log("  #{l}") }
    end

    # Where block_random will run in plain Ruby, do the key's part of its HMAC
    # now, in the boot, where it is kept: queries then skip it.
    def keep_block_random_key
      key = ENV[JuggaloIcp.block_random_key]
      return if key.nil? || key.empty? || JuggaloIcp.native_hmac? || defined?(::OpenSSL::HMAC)

      JuggaloIcp.hmac_states(key)
    rescue StandardError => e
      JuggaloIcp.log("boot: block_random's key: #{first_line(e)}")
    end

    def warm_up
      path = @settings["warm_up"]
      return unless path

      mark = clock
      begin
        res = query({ method: "GET", url: path, headers: [%w[host localhost]], body: "".b })
        outcome = res[:upgrade] ? "upgrade" : res[:status_code].to_s
      rescue Exception => e # rubocop:disable Lint/RescueException
        outcome = first_line(e)
      end
      JuggaloIcp.log("warm-up GET #{path} #{outcome}")
      JuggaloIcp.log("boot warm_up #{clock - mark}")
    end

    def read_settings(given)
      settings = DEFAULTS.dup
      given ||= {}
      unless given.respond_to?(:each_pair)
        JuggaloIcp.log("settings: not a map (#{given.class}); using the defaults")
        return settings
      end
      given.each_pair do |key, value|
        key = key.to_s
        unless DEFAULTS.key?(key)
          JuggaloIcp.log("settings: unknown key #{key}, ignored")
          next
        end
        if valid_setting?(key, value)
          settings[key] = value
        else
          JuggaloIcp.log("settings: #{key} #{value.inspect} is not valid; using #{DEFAULTS[key].inspect}")
        end
      end
      JuggaloIcp.block_random_key = settings["block_random_key"]
      settings
    end

    def valid_setting?(key, value)
      case key
      when "warm_up" then value == false || (value.is_a?(String) && value.start_with?("/"))
      else value.is_a?(String) && !value.empty?
      end
    end

    # The query/update refusal that an update would not meet, by name, so the
    # Server loads where IC and OpenSSL are not defined. Walks `cause`.
    def query_refusal(error)
      seen = 0
      while error && seen < 10
        names = error.class.ancestors.map(&:name)
        return "SecureRandomBlocked" if names.include?("IC::SecureRandomBlocked")
        if names.include?("OpenSSL::OpenSSLError") && error.message.to_s.include?("refused in a query")
          return error.class.name.to_s.split("::").last
        end

        error = error.cause
        seen += 1
      end
      nil
    end

    # Not yet seeded, anywhere in the cause chain: IC::SecureRandomBlocked,
    # or on `full` (ruby_wasm_builder 0.17.2 on) OpenSSL's refusal of a draw
    # before the boot's first raw_rand reply. Both by name and message, so
    # the Server loads where IC and OpenSSL are not defined.
    def blocked?(error)
      seen = 0
      while error && seen < 10
        names = error.class.ancestors.map(&:name)
        return true if names.include?("IC::SecureRandomBlocked")
        return true if names.include?("OpenSSL::OpenSSLError") && error.message.to_s.include?(NOT_SEEDED_BY_OPENSSL)

        error = error.cause
        seen += 1
      end
      false
    end

    NOT_SEEDED_BY_OPENSSL = "refused before the canister's first raw_rand reply"

    def not_yet_seeded(req)
      waited = @booted_at ? (Time.now - @booted_at).to_i : 0
      if waited < STARVED_AFTER
        JuggaloIcp.log("not yet seeded #{req[:method]} #{req[:url]}: 503, Retry-After 1")
        return seeded_reply("1", NOT_YET_SEEDED)
      end

      JuggaloIcp.log("not yet seeded #{req[:method]} #{req[:url]}: 503, Retry-After 30 (#{waited}s since the boot: " \
                     "the reseed's raw_rand isn't getting through; a balance close to the freezing threshold refuses " \
                     "outgoing calls: check icp canister status, and top up)")
      seeded_reply("30", "the canister is still waiting for randomness from the IC, #{waited} seconds after it " \
                         "restarted; try again later")
    end

    def seeded_reply(retry_after, text)
      { status_code: 503,
        headers: [["content-type", "text/plain; charset=utf-8"], ["retry-after", retry_after], %w[cache-control no-store]],
        body: "#{text}\n".b, upgrade: nil }
    end

    # A query's 500 that the app caught, other than a refusal: one line, with
    # the error's class, the first line of its message and its first app
    # frame (Rails' backtrace cleaner's first line where there is one). With
    # QuietQueryTraces in the stack, this is the only line that query logs.
    def caught_in_query(req, res, env)
      error = CAUGHT.lazy.map { |k| env[k] }.find { |e| e.is_a?(Exception) }
      return unless error

      frame = app_frame(error, env["action_dispatch.backtrace_cleaner"])
      line = "query #{req[:method]} #{req[:url]}: #{res[:status_code]} #{first_line(error)[0, 300]}"
      JuggaloIcp.log(frame ? "#{line} (#{frame})" : line)
    rescue StandardError
      nil
    end

    def app_frame(error, cleaner)
      trace = Array(error.backtrace)
      cleaned = cleaner.respond_to?(:clean) ? Array(cleaner.clean(trace)) : []
      cleaned.first || trace.find { |l| !l.match?(%r{/(gems|vendor|rubygems|ruby/\d)[/.]}) } || trace.first
    end

    def upgraded(req, refusal)
      JuggaloIcp.log("upgraded #{req[:method]} #{req[:url]}: #{refusal}")
      JuggaloIcp.upgrade
    end

    def unavailable
      { status_code: 503, headers: [["content-type", "text/plain; charset=utf-8"]],
        body: "#{unavailable_reason}\n".b, upgrade: nil }
    end

    def unavailable_reason
      case @state
      when :failed then "the Installed Application's boot failed: #{first_line(@error)} (#{LOGS})"
      else "nothing installed yet"
      end
    end

    def refuse(reason)
      return ::IC.refuse(reason) if defined?(::IC) && ::IC.respond_to?(:refuse)

      raise Refused, reason
    end

    def first_line(error) = "#{error.class}: #{error.message.to_s.lines.first.to_s.chomp}"

    def clock = Process.clock_gettime(CLOCK, :nanosecond)
  end
end
