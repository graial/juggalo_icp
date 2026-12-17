# frozen_string_literal: true

require "tmpdir"
require "stringio"
require_relative "../lib/juggalo_icp/setup"

RSpec.describe JuggaloIcp::Setup do
  around do |example|
    Dir.mktmpdir("juggalo-setup") do |dir|
      @dir = dir
      example.run
    end
  end

  DID = <<~DID
    // the quickstart's interface
    type HttpRequest = record { method : text; url : text; headers : vec record { text; text }; body : blob };
    service : {
      http_request : (HttpRequest) -> (HttpResponse) query;
      http_request_update : (HttpUpdateRequest) -> (HttpResponse);
      visit : () -> (nat64);
      count : () -> (nat64) query;
      "story_add" : (record { word : text; by : opt text }) -> (variant { ok; err : text });
      install_put : (vec InstallFile) -> (text);
      installed : () -> (Installed) query;
      /* a comment; with a semicolon */
      system_time : () -> (nat64) query;
    }
  DID

  # As Installer 0.7.0's setup leaves app.rb: its block names no constant.
  INSTALLER_APP = <<~RB
    # >>> ruby_wasm_ic_installer (written by `ruby_wasm_ic_installer setup`; edit outside these lines)
    $LOAD_PATH.unshift(File.join(__dir__, "vendor/ruby_wasm_ic_installer"))
    require_relative "boot_manifest"
    require "ruby_wasm_ic_installer/canister"
    # <<< ruby_wasm_ic_installer

    def count = 42
    def system_time = IC.time
  RB

  INTERFACE = <<~RB
    http_gateway
    update :visit, takes: [], returns: Nat64

    # >>> ruby_wasm_ic_installer (written by `ruby_wasm_ic_installer setup`; edit outside these lines)
    type :InstallFile, record(path: Text, body: Blob)
    update :install_put,           takes: [Vec[:InstallFile]], returns: Text
    query  :installed,             takes: [],                  returns: :Installed
    # <<< ruby_wasm_ic_installer
  RB

  def write(name, text) = File.write(File.join(@dir, name), text)
  def app_rb = File.read(File.join(@dir, "app.rb"), encoding: "UTF-8")
  def setup(**opts) = described_class.new(@dir, out: StringIO.new, **opts).run

  it "reads only the service's method names from the .did" do
    expect(described_class.methods_of(DID))
      .to eq(%w[http_request http_request_update visit count story_add install_put installed system_time])
  end

  it "finds the methods other tools declare in their marked blocks, but not its own" do
    source = INTERFACE + "# >>> juggalo_icp\nupdate :mine, takes: [], returns: Nat64\n# <<< juggalo_icp\n"
    expect(described_class.declared_by_others(source))
      .to eq("install_put" => "ruby_wasm_ic_installer", "installed" => "ruby_wasm_ic_installer")
  end

  {
    "its block's marker" => "# >>> ruby_wasm_ic_installer (written by setup)\n# <<< ruby_wasm_ic_installer\n",
    "its require" => "require \"ruby_wasm_ic_installer/canister\"\n",
    "its constant" => "RubyWasmIcInstaller::Canister.data_path(:visits)\n"
  }.each do |sign, text|
    it "recognises the Installer by #{sign} alone" do
      write("app.rb", text)
      notes = setup.notes
      expect(app_rb).to include("root: RubyWasmIcInstaller::Canister.application_dir,")
      expect(notes.grep(/the Installer's names \(found: /).size).to eq(1)
    end
  end

  it "doesn't count a sign inside its own fence" do
    write("app.rb", "#{described_class::FENCE_START}\nRubyWasmIcInstaller::Canister\n#{described_class::FENCE_END}\n")
    setup
    expect(app_rb).not_to include("RubyWasmIcInstaller")
  end

  it "vendors lib/ beside app.rb, without setup itself" do
    write("app.rb", INSTALLER_APP)
    setup
    vendored = Dir.glob("**/*.rb", base: File.join(@dir, "vendor/juggalo_icp")).sort
    expect(vendored).to eq(%w[juggalo_icp.rb juggalo_icp/server.rb juggalo_icp/sha256.rb juggalo_icp/version.rb])
  end

  it "writes the Installer's fence and the one-liners, skipping methods app.rb defines or other tools declare" do
    write("app.rb", INSTALLER_APP)
    write("ic-interface.did", DID)
    write("ic-interface.rb", INTERFACE)
    notes = setup.notes
    expect(app_rb).to eq(INSTALLER_APP + <<~FENCE)
      # >>> juggalo_icp (written by `juggalo_icp setup`; edit outside these lines)
      $LOAD_PATH.unshift(File.join(__dir__, "vendor/juggalo_icp"))
      require "juggalo_icp/server"
      SERVER = JuggaloIcp::Server.boot(
        root: RubyWasmIcInstaller::Canister.application_dir,
        settings: RubyWasmIcInstaller::Canister.server_settings,
      ) { |error| RubyWasmIcInstaller::Canister.boot_finished(error) }
      def http_request(req) = SERVER.query(req)
      def http_request_update(req) = SERVER.update(req)
      def visit(*args) = SERVER.call(:visit, *args)
      def story_add(*args) = SERVER.call(:story_add, *args)
      # <<< juggalo_icp
    FENCE
    expect(notes).to include("skipped count: app.rb defines it outside the fence",
                             "skipped system_time: app.rb defines it outside the fence",
                             "skipped install_put: declared in ruby_wasm_ic_installer's block in ic-interface.rb",
                             "skipped installed: declared in ruby_wasm_ic_installer's block in ic-interface.rb")
  end

  it "writes a neutral fence without the Installer" do
    write("app.rb", "# my app\n")
    setup
    expect(app_rb).to include('SERVER = JuggaloIcp::Server.boot(root: File.join(__dir__, "application"))')
    expect(app_rb).not_to include("RubyWasmIcInstaller")
  end

  it "replaces only the fence when run again, keeping what's around it" do
    write("app.rb", "# before\n#{described_class::FENCE_START}\nold stuff\n#{described_class::FENCE_END}\n# after\n")
    write("ic-interface.did", DID)
    setup
    first = app_rb
    expect(first).to start_with("# before\n# >>> juggalo_icp (written")
    expect(first).to end_with("# <<< juggalo_icp\n# after\n")
    expect(first).not_to include("old stuff")
    expect(setup.notes).to include("app.rb's fence is up to date (a neutral root; edit it outside the fence)")
    expect(app_rb).to eq(first)
  end

  it "points out a boot_finished call outside the fence" do
    write("app.rb", "#{INSTALLER_APP}RubyWasmIcInstaller::Canister.boot_finished(nil)\n")
    expect(setup.notes.last).to start_with("app.rb calls RubyWasmIcInstaller::Canister.boot_finished outside the fence")
  end

  it "reads the methods ic-interface.rb declares on lines of their own, outside other tools' blocks" do
    source = "#{INTERFACE}query :count, takes: [], returns: Nat64\n  update \"story_add\", takes: []\n# update :commented\n"
    expect(described_class.declared_in_interface(source)).to eq(%w[visit count story_add])
  end

  it "writes a line for a method ic-interface.rb declares that the .did doesn't list yet, and says so" do
    write("app.rb", INSTALLER_APP)
    write("ic-interface.did", DID)
    write("ic-interface.rb", "#{INTERFACE}update :icrc37_approve_tokens, takes: [], returns: Nat64\n")
    notes = setup.notes
    expect(app_rb).to include("def icrc37_approve_tokens(*args) = SERVER.call(:icrc37_approve_tokens, *args)")
    expect(notes).to include(start_with("ic-interface.rb declares icrc37_approve_tokens, which ic-interface.did doesn't list yet"))
  end

  describe "check" do
    def check = described_class.new(@dir, check: true, out: StringIO.new).tap { |s| @status = s.check }

    before do
      write("app.rb", INSTALLER_APP)
      write("ic-interface.did", DID)
      write("ic-interface.rb", INTERFACE)
    end

    it "is 1 before setup, and writes nothing" do
      notes = check.notes
      expect(@status).to eq(1)
      expect(app_rb).to eq(INSTALLER_APP)
      expect(Dir.exist?(File.join(@dir, "vendor"))).to be(false)
      expect(notes).to include("  + def visit(*args) = SERVER.call(:visit, *args)", "setup would change 2 thing(s)")
    end

    it "is 0 after setup" do
      setup
      expect(check.notes.last).to start_with("setup is current in")
      expect(@status).to eq(0)
    end

    it "is 1 when a vendored file or the fence has drifted" do
      setup
      File.write(File.join(@dir, "vendor/juggalo_icp/juggalo_icp/version.rb"), "# old\n")
      File.write(File.join(@dir, "app.rb"), app_rb.sub("def visit", "def visit_old"))
      notes = check.notes
      expect(@status).to eq(1)
      expect(notes).to include("  differs: juggalo_icp/version.rb", "  - def visit_old(*args) = SERVER.call(:visit, *args)")
    end

    it "names every Declared Method app.rb has no method for, as the Base Module would trap on" do
      setup
      write("ic-interface.rb", "#{INTERFACE}update :icrc37_approve_tokens, takes: []\nquery :icrc37_max_approvals_per_token_or_collection, takes: []\n")
      notes = check.notes
      expect(@status).to eq(1)
      expect(check.missing).to eq(%w[icrc37_approve_tokens icrc37_max_approvals_per_token_or_collection])
      expect(notes.last).to eq("app.rb defines no top-level method for 2 Declared Method(s), and the canister would trap " \
                               "at install: icrc37_approve_tokens, icrc37_max_approvals_per_token_or_collection. " \
                               "Run `juggalo_icp setup`.")
      setup
      expect(check.missing).to be_empty
      expect(@status).to eq(0)
    end

    it "doesn't count a method app.rb defines itself, or another tool's, as missing" do
      expect(check.missing).to eq(%w[visit story_add])
    end

    it "exits with its status from the command line" do
      exe = File.expand_path("../exe/juggalo_icp", __dir__)
      expect(system(RbConfig.ruby, exe, "setup", "--check", @dir, out: File::NULL)).to be(false)
      out = IO.popen([RbConfig.ruby, exe, "setup", "--check", @dir], &:read)
      expect(out.lines.last).to include("Declared Method(s)", "visit, story_add")
      setup
      expect(system(RbConfig.ruby, exe, "setup", "--check", @dir, out: File::NULL)).to be(true)
    end
  end

  describe "whatever the locale" do
    around do |example|
      saved = [Encoding.default_external, Encoding.default_internal]
      Encoding.default_external = Encoding::US_ASCII
      example.run
    ensure
      Encoding.default_external, Encoding.default_internal = saved
    end

    it "reads app.rb, ic-interface.rb and ic-interface.did as UTF-8 (an em dash under LANG unset)" do
      write("app.rb", "# the app \u2014 with a dash\n#{INSTALLER_APP}")
      File.write(File.join(@dir, "ic-interface.did"), "// \u2014\n#{DID}", encoding: "UTF-8")
      File.write(File.join(@dir, "ic-interface.rb"), "# Interface \u2014 note\n#{INTERFACE}", encoding: "UTF-8")
      notes = setup.notes
      expect(app_rb).to include("def visit(*args) = SERVER.call(:visit, *args)")
      expect(app_rb).to start_with("# the app \u2014 with a dash\n")
      expect(notes).to include("skipped install_put: declared in ruby_wasm_ic_installer's block in ic-interface.rb")
    end

    it "stops before writing anything when a file isn't UTF-8" do
      write("app.rb", INSTALLER_APP)
      File.binwrite(File.join(@dir, "ic-interface.rb"), "# \xff\n".b)
      expect { setup }.to raise_error(described_class::Error, /ic-interface.rb is not valid UTF-8/)
      expect(Dir.exist?(File.join(@dir, "vendor"))).to be(false)
      expect(app_rb).to eq(INSTALLER_APP)
    end
  end

  it "changes nothing with dry_run" do
    write("app.rb", INSTALLER_APP)
    notes = setup(dry_run: true).notes
    expect(app_rb).to eq(INSTALLER_APP)
    expect(Dir.exist?(File.join(@dir, "vendor"))).to be(false)
    expect(notes.first).to start_with("would vendor juggalo_icp")
  end

  it "refuses a directory with no app.rb" do
    expect { setup }.to raise_error(described_class::Error, /no app.rb/)
  end

  it "makes an app.rb that boots and answers, with the vendored Server" do
    write("app.rb", "# my app\n")
    write("ic-interface.did", DID)
    Dir.mkdir(File.join(@dir, "application"))
    File.write(File.join(@dir, "application/config.ru"), "run ->(env) { [200, {}, [env['ic.call']]] }\n")
    setup
    script = <<~RB
      $stdout = File.open(File::NULL, "w")
      load #{File.join(@dir, 'app.rb').inspect}
      JuggaloIcp.handle(:visit) { 7 }
      res = http_request({ method: "GET", url: "/", headers: [["host", "x.icp0.io"]], body: "".b })
      STDOUT.write [res[:body], visit].inspect
    RB
    out = IO.popen([RbConfig.ruby, "-e", script], &:read)
    expect(out).to eq('["query", 7]')
  end
end
