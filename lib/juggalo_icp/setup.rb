# frozen_string_literal: true

require "fileutils"

module JuggaloIcp
  # `juggalo_icp setup [dir]`: on the host, never in a canister. Re-runnable.
  #
  # 1. Vendors this gem's lib/ next to app.rb, in vendor/juggalo_icp/.
  # 2. Writes the fence in app.rb, between FENCE_START and FENCE_END, and
  #    nothing outside it. With the Installer's names when app.rb shows the
  #    Installer outside the fence (INSTALLER_SIGNS); else a neutral fence.
  # 3. In the fence, one line per method of ic-interface.did's service, and
  #    per `update :name` / `query :name` line of ic-interface.rb that the .did
  #    doesn't list yet (0.3.6), except the gateway's two, any method app.rb
  #    defines outside the fence, and any method another tool declares in its
  #    own marked block in ic-interface.rb (`# >>> tool` ... `# <<< tool`),
  #    such as the Installer's.
  #
  # `check` writes nothing and returns 0 when all is current, else 1. When a
  # Declared Method has no top-level method in app.rb (the Base Module traps
  # at install for that), its last line names them all (0.3.6).
  class Setup
    FENCE_START = "# >>> juggalo_icp"
    FENCE_END = "# <<< juggalo_icp"
    HEADER = "#{FENCE_START} (written by `juggalo_icp setup`; edit outside these lines)".freeze
    INSTALLER = "RubyWasmIcInstaller::Canister"
    # Any one of these in app.rb, outside the fence, means the Installer is in.
    INSTALLER_SIGNS = ["# >>> ruby_wasm_ic_installer", 'require "ruby_wasm_ic_installer/canister"', INSTALLER].freeze
    TOOL = "juggalo_icp"
    GATEWAY = %w[http_request http_request_update].freeze
    LIB = File.expand_path("..", __dir__)
    NOT_VENDORED = %w[juggalo_icp/setup.rb].freeze

    class Error < StandardError; end

    attr_reader :dir, :notes

    def initialize(dir = nil, dry_run: false, check: false, out: $stdout)
      @dir = File.expand_path(dir || self.class.find_dir)
      @dry_run = dry_run || check
      @check = check
      @changes = 0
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

      # Read everything it parses before writing anything, so a bad file
      # stops it with nothing changed.
      [app_rb, did, interface_rb].each { |f| read_text(f) if File.file?(f) }
      vendor
      write_fence
      self
    end

    # For scripts: writes nothing; 0 when vendor/ and the fence are current.
    def check
      run
      note(@changes.zero? ? "setup is current in #{rel(@dir)}" : "setup would change #{@changes} thing(s)")
      unless missing.empty?
        note("app.rb defines no top-level method for #{missing.size} Declared Method(s), " \
             "and the canister would trap at install: #{missing.join(', ')}. Run `juggalo_icp setup`.")
      end
      @changes.zero? && missing.empty? ? 0 : 1
    end

    # The Declared Methods app.rb (fence or not) defines no top-level method
    # for, as it is on disk: what the Base Module would trap on at install.
    # Not the gateway's two (http_gateway's), nor other tools' (their blocks).
    def missing
      @missing ||= begin
        source = read_text(app_rb)
        others = File.file?(interface_rb) ? self.class.declared_by_others(read_text(interface_rb)) : {}
        (declared - others.keys).reject { |name| source.match?(/^def\s+(self\.)?#{Regexp.escape(name)}\b/) }
      end
    end

    def app_rb = File.join(@dir, "app.rb")
    def did = File.join(@dir, "ic-interface.did")
    def interface_rb = File.join(@dir, "ic-interface.rb")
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

    # Methods other tools declare in their marked blocks of ic-interface.rb:
    # { "install_put" => "ruby_wasm_ic_installer", ... }.
    def self.declared_by_others(interface_source)
      found = {}
      interface_source.scan(/^# >>> ([\w.-]+)[^\n]*\n(.*?)^# <<< \1\b/m) do |tool, body|
        next if tool == TOOL

        body.scan(/^\s*(?:update|query)\s+:(\w+)/) { |(name)| found[name] ||= tool }
      end
      found
    end

    # The methods ic-interface.rb declares on lines of their own, `update :name`
    # or `query :name`, outside every tool's marked block. Read, not evaluated:
    # a method declared any other way is found in the .did only.
    def self.declared_in_interface(interface_source)
      rest = interface_source.gsub(/^# >>> ([\w.-]+)[^\n]*\n.*?^# <<< \1\b[^\n]*/m, "")
      rest.scan(/^\s*(?:update|query)\s+(?::|")(\w+)/).flatten.uniq
    end

    # The first sign of the Installer in app.rb outside the fence, or nil.
    def self.installer_sign(source) = INSTALLER_SIGNS.find { |sign| outside(source).include?(sign) }

    # app.rb's text with the fence (and its lines) taken out.
    def self.outside(source)
      start = source.index(FENCE_START)
      stop = start && source.index(FENCE_END, start)
      return source unless start && stop

      source[0...start] + source[(source.index("\n", stop) || source.length)..]
    end

    def fence(source)
      rest = self.class.outside(source)
      installer = self.class.installer_sign(source)
      others = File.file?(interface_rb) ? self.class.declared_by_others(read_text(interface_rb)) : {}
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
        if others.key?(name)
          note("skipped #{name}: declared in #{others[name]}'s block in ic-interface.rb")
        elsif rest.match?(/^\s*def\s+(self\.)?#{Regexp.escape(name)}\b/)
          note("skipped #{name}: app.rb defines it outside the fence")
        else
          lines << "def #{name}(*args) = SERVER.call(:#{name}, *args)"
        end
      end
      [lines << FENCE_END, installer]
    end

    private

    # The .did's methods, then any ic-interface.rb declares that the .did
    # doesn't list yet (it is rewritten only when the packer writes it).
    def declared
      @declared ||= begin
        from_did = File.file?(did) ? self.class.methods_of(read_text(did)) : []
        from_rb = File.file?(interface_rb) ? self.class.declared_in_interface(read_text(interface_rb)) : []
        newer = from_rb - from_did - GATEWAY
        if !File.file?(did)
          note("no ic-interface.did beside app.rb: #{newer.empty? ? 'no declared methods written' : 'methods taken from ic-interface.rb'}")
        elsif !newer.empty?
          note("ic-interface.rb declares #{newer.join(', ')}, which ic-interface.did doesn't list yet; " \
               "writing them too (the packer rewrites the .did)")
        end
        (from_did | from_rb) - GATEWAY
      end
    end

    def vendor
      files = Dir.glob("**/*.rb", base: LIB).sort - NOT_VENDORED
      there = Dir.exist?(vendor_dir) ? Dir.glob("**/*", base: vendor_dir).select { |f| File.file?(File.join(vendor_dir, f)) }.sort : []
      differ = files.reject { |f| there.include?(f) && File.binread(File.join(vendor_dir, f)) == File.binread(File.join(LIB, f)) }
      extra = there - files
      if differ.empty? && extra.empty?
        note("#{rel(vendor_dir)} holds juggalo_icp #{VERSION}")
        return
      end
      @changes += 1
      note("#{verb('vendored', 'would vendor')} juggalo_icp #{VERSION} (#{files.size} files) into #{rel(vendor_dir)}")
      if @check
        differ.each { |f| note("  differs: #{f}") }
        extra.each { |f| note("  not in #{VERSION}: #{f}") }
      end
      return if @dry_run

      FileUtils.rm_rf(vendor_dir)
      files.each do |f|
        FileUtils.mkdir_p(File.dirname(File.join(vendor_dir, f)))
        FileUtils.cp(File.join(LIB, f), File.join(vendor_dir, f))
      end
    end

    def write_fence
      source = read_text(app_rb)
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
      kind = installer ? "the Installer's names (found: #{installer})" : "a neutral root; edit it outside the fence"
      if updated == source
        note("app.rb's fence is up to date (#{kind})")
      else
        @changes += 1
        note("#{verb('wrote', 'would write')} the fence in #{rel(app_rb)} (#{kind})")
        show_fence_change(source, text) if @check
      end
      if self.class.outside(updated).match?(/#{Regexp.escape(INSTALLER)}\.boot_finished/)
        note("app.rb calls #{INSTALLER}.boot_finished outside the fence; the fence's block calls it now, so remove that call")
      end
      File.write(app_rb, updated) unless @dry_run || updated == source
    end

    def show_fence_change(source, text)
      start = source.index(FENCE_START)
      stop = start && source.index(FENCE_END, start)
      old = start && stop ? source[start...(source.index("\n", stop) || source.length)].lines.map(&:chomp) : []
      new = text.lines.map(&:chomp)
      (old - new).each { |l| note("  - #{l}") }
      (new - old).each { |l| note("  + #{l}") }
    end

    # The files it parses are UTF-8 whatever the locale (LANG unset in a
    # container or CI makes Ruby's default US-ASCII).
    def read_text(path)
      text = File.read(path, encoding: "UTF-8")
      raise Error, "#{rel(path)} is not valid UTF-8; nothing was changed" unless text.valid_encoding?

      text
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
