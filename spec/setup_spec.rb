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
      /* a comment; with a semicolon */
      system_time : () -> (nat64) query;
    }
  DID

  INSTALLER_APP = <<~RB
    require_relative "boot_manifest"
    RubyWasmIcInstaller::Canister.boot!

    def count = 42
    def system_time = IC.time
  RB

  def write(name, text) = File.write(File.join(@dir, name), text)
  def app_rb = File.read(File.join(@dir, "app.rb"))
  def setup(**opts) = described_class.new(@dir, out: StringIO.new, **opts).run

  it "reads only the service's method names from the .did" do
    expect(described_class.methods_of(DID)).to eq(%w[http_request http_request_update visit count story_add system_time])
  end

  it "vendors lib/ beside app.rb, without setup itself" do
    write("app.rb", INSTALLER_APP)
    setup
    vendored = Dir.glob("**/*.rb", base: File.join(@dir, "vendor/juggalo_icp")).sort
    expect(vendored).to eq(%w[juggalo_icp.rb juggalo_icp/server.rb juggalo_icp/sha256.rb juggalo_icp/version.rb])
  end

  it "writes the Installer's fence and the one-liners, skipping methods app.rb defines" do
    write("app.rb", INSTALLER_APP)
    write("ic-interface.did", DID)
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
                             "skipped system_time: app.rb defines it outside the fence")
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
