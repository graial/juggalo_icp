# frozen_string_literal: true

require "fileutils"

module JuggaloIcp
  # `juggalo_icp setup [dir]`: on the host, never in a canister. Re-runnable.
  #
  # 1. Vendors this gem's lib/ next to app.rb, in vendor/juggalo_icp/.
  # 2. Writes the fence in app.rb, between FENCE_START and FENCE_END, and
  #    nothing outside it. With the Installer's names when app.rb mentions
  #    RubyWasmIcInstaller::Canister outside the fence; else a neutral fence.
  # 3. In the fence, one line per method of ic-interface.did's service, except
  #    the gateway's two and any method app.rb defines outside the fence.
  class Setup
    FENCE_START = "# >>> juggalo_icp"
    FENCE_END = "# <<< juggalo_icp"
    HEADER = "#{FENCE_START} (written by `juggalo_icp setup`; edit outside these lines)".freeze
    INSTALLER = "RubyWasmIcInstaller::Canister"
    GATEWAY = %w[http_request http_request_update].freeze
    LIB = File.expand_path("..", __dir__)
    NOT_VENDORED = %w[juggalo_icp/setup.rb].freeze

    class Error < StandardError; end

    attr_reader :dir, :notes

    def initialize(dir = nil, dry_run: false, out: $stdout)
      @dir = File.expand_path(dir || self.class.find_dir)
      @dry_run = dry_run
      @out = out
      @notes = []
    end

    # The first of backend/ and backend/app/ that holds app.rb.
    def self.find_dir
      %w[backend backend/app].find { |d| File.file?(File.join(d, "app.rb")) } ||
        raise(Error, "no app.rb in backend/ or backend/app/; name the directory that holds it")
    end

    def run
      raise Error, "no app.rb in #{@dir}" unless File.file?(app_rb)

      vendor
      write_fence
      self
    end

    def app_rb = File.join(@dir, "app.rb")
    def did = File.join(@dir, "ic-interface.did")
    def vendor_dir = File.join(@dir, "vendor", "juggalo_icp")

    # The service's method names, in order. Only the names are read.
    def self.methods_of(did_source)
      source = did_source.gsub(%r{/\*.*?\*/}m, "").gsub(%r{//[^\n]*}, "")
      at = source =~ /\bservice\b/
      return [] unless at

      open = source.index("{", at)
      return [] unless open

      entries = [+""]
      depth = 0
      source[(open + 1)..].each_char do |c|
        case c
        when "{", "(" then depth += 1
        when "}", ")"
          break if depth.zero?

          depth -= 1
        when ";"
          if depth.zero?
            entries << +""
            next
          end
        end
        entries.last << c
      end
      entries.filter_map { |e| e[/\A\s*"?([A-Za-z_][A-Za-z0-9_]*)"?\s*:/, 1] }
    end

    # app.rb's text with the fence (and its lines) taken out.
    def self.outside(source)
      start = source.index(FENCE_START)
      stop = start && source.index(FENCE_END, start)
      return source unless start && stop

      source[0...start] + source[(source.index("\n", stop) || source.length)..]
    end

    def fence(source)
      rest = self.class.outside(source)
      installer = rest.include?(INSTALLER)
      lines = [HEADER, '$LOAD_PATH.unshift(File.join(__dir__, "vendor/juggalo_icp"))', 'require "juggalo_icp/server"']
      if installer
        lines += [
          "SERVER = JuggaloIcp::Server.boot(",
          "  root: #{INSTALLER}.application_dir,",
          "  settings: #{INSTALLER}.server_settings,",
          ") { |error| #{INSTALLER}.boot_finished(error) }"
        ]
      else
        lines << 'SERVER = JuggaloIcp::Server.boot(root: File.join(__dir__, "application"))'
      end
      lines += ["def http_request(req) = SERVER.query(req)", "def http_request_update(req) = SERVER.update(req)"]
      declared.each do |name|
        if rest.match?(/^\s*def\s+(self\.)?#{Regexp.escape(name)}\b/)
          note("skipped #{name}: app.rb defines it outside the fence")
        else
          lines << "def #{name}(*args) = SERVER.call(:#{name}, *args)"
        end
      end
      [lines << FENCE_END, installer]
    end

    private

    def declared
      unless File.file?(did)
        note("no ic-interface.did beside app.rb: no declared methods written")
        return []
      end
      self.class.methods_of(File.read(did)) - GATEWAY
    end

    def vendor
      files = Dir.glob("**/*.rb", base: LIB).sort - NOT_VENDORED
      note("#{verb('vendored', 'would vendor')} juggalo_icp #{VERSION} (#{files.size} files) into #{rel(vendor_dir)}")
      return if @dry_run

      FileUtils.rm_rf(vendor_dir)
      files.each do |f|
        FileUtils.mkdir_p(File.dirname(File.join(vendor_dir, f)))
        FileUtils.cp(File.join(LIB, f), File.join(vendor_dir, f))
      end
    end

    def write_fence
      source = File.read(app_rb)
      lines, installer = fence(source)
      text = "#{lines.join("\n")}\n"
      start = source.index(FENCE_START)
      stop = start && source.index(FENCE_END, start)
      updated =
        if start && stop
          source[0...start] + text + source[((source.index("\n", stop) || (source.length - 1)) + 1)..].to_s
        else
          source + (source.empty? || source.end_with?("\n") ? "" : "\n") + text
        end
      kind = installer ? "the Installer's names" : "a neutral root; edit it outside the fence"
      if updated == source
        note("app.rb's fence is up to date (#{kind})")
      else
        note("#{verb('wrote', 'would write')} the fence in #{rel(app_rb)} (#{kind})")
      end
      if self.class.outside(updated).match?(/#{Regexp.escape(INSTALLER)}\.boot_finished/)
        note("app.rb calls #{INSTALLER}.boot_finished outside the fence; the fence's block calls it now, so remove that call")
      end
      File.write(app_rb, updated) unless @dry_run || updated == source
    end

    def verb(done, dry) = @dry_run ? dry : done

    def note(line)
      @notes << line
      @out.puts(line)
    end

    def rel(path)
      here = "#{Dir.pwd}/"
      path.start_with?(here) ? path.delete_prefix(here) : path
    end
  end
end
