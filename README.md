# juggalo_icp

This rack-based gem is being evolved into a production server designed and 
optimized for the Internet Computer on-chain runtime.

check it out in action via Philippine Ruby Users' Group's quickstarts:
Roda - https://gitlab.com/phrug/phrug-icp-demo
Rails - https://gitlab.com/phrug/phrug-icp-demo-rails

I've endeavoured to make it interchangeable with servers like Puma (which 
can't run, because the IC runtime is single-threaded only).

Serve a [Rack](https://github.com/rack/rack) app from a Ruby canister on the
Internet Computer, through the IC HTTP gateway. For canisters packed by
[ruby_wasm_builder](https://gitlab.com/phrug/ruby_wasm_builder) from 0.7.0.

Pure Ruby, no dependencies. It works the same on the `minimal` and `full`
Builds: it names no standard library, no C extension and no `Encoding`
constant.

## Two pieces

- **The Adapter**, `require "juggalo_icp"`: turns one gateway request into a
  Rack env and a Rack response back into the gateway's record, and applies the
  query/update rule. About 150 lines, no dependency. Copy just this if you
  boot your app yourself.
- **The Server**, `require "juggalo_icp/server"` (from 0.3.0): boots your app
  from its rackup file, answers the gateway for it, hands your canister's
  other Candid methods to it, and gives queries Block Randomness. It needs
  Rack, carried in your Application.

## Setting up the Server

```bash
gem install juggalo_icp
juggalo_icp setup            # or: juggalo_icp setup --dry-run path/to/dir
juggalo_icp setup --check    # exits 1 if vendor/ or the fence is out of date
```

**Run `setup --check` before every pack.** A method declared in
`ic-interface.rb` with no line in the fence passes everything on the host and
then traps the install (`ic-interface.rb declares X, and app.rb defines no
top-level method X`). `--check` exits 1 and names every such method on its last
line, so a Rakefile can chain it:

```ruby
task :pack do
  sh "juggalo_icp setup --check" # stops here, naming what the fence lacks
  # ... then your pack step
end
```

The vendored copy holds only the canister half, so a host-side probe can't call
`setup` from there. From the gem on the host it can:
`JuggaloIcp::Setup.new(dir, check: true, out: StringIO.new).missing` lists the
Declared Methods `app.rb` has no top-level method for.

`setup` works in the directory that holds `app.rb` (`backend/`, else
`backend/app/`, else the one you name). It's safe to run again, after every
upgrade of the gem:

1. It copies the gem's `lib/` to `vendor/juggalo_icp/` beside `app.rb`.
2. It writes the fence in `app.rb`, and touches nothing outside it:

   ```ruby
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
   # <<< juggalo_icp
   ```

   That's the fence when `app.rb` uses
   [ruby_wasm_ic_installer](https://github.com/graial/ruby_wasm_ic_installer)
   (`app.rb` has the Installer's `# >>> ruby_wasm_ic_installer` block, its
   `require "ruby_wasm_ic_installer/canister"`, or names
   `RubyWasmIcInstaller::Canister`; `setup` prints which it found). Otherwise the boot line is
   `JuggaloIcp::Server.boot(root: File.join(__dir__, "application"))`: to
   change it, copy the fence's lines outside the markers and delete the
   markers. If `app.rb` calls `boot_finished` itself, `setup` says so: the
   fence's block calls it now.
3. It writes one line per method of `ic-interface.did`'s `service` (and per
   `update :name` / `query :name` line of `ic-interface.rb` that the `.did`
   doesn't list yet, saying so), except
   the gateway's two, any method `app.rb` already defines outside the fence,
   and any method another tool declares in its own marked block of
   `ic-interface.rb` (such as the Installer's `install_*`). It prints each
   one it skips.

The gem defines no top-level methods; the fence does.

### The boot

`JuggaloIcp::Server.boot(root:, settings: {}) { |error| … }` runs while
`app.rb` is evaluated, after anything that sets `ENV` or the load path (the
Server does neither).

### Server Settings

`settings:` takes string or symbol keys (an installer's YAML map, or your
own). An unknown key is logged and ignored; a wrong value is logged and the
default used.

| key | default | meaning |
|---|---|---|
| `rackup` | `config.ru` | the rackup file, relative to `root` |
| `warm_up` | `/` | the Warm-up Request's path; `false` for none |
| `block_random_key` | `BLOCK_RANDOM_KEY` | the `ENV` name of Block Randomness's key |

### Declared methods

Answer each method the fence lists by registering a Handler in your app:

```ruby
JuggaloIcp.handle(:visit) { Visit.create!.id }
```

Arguments arrive as Candid decoded them, and the Handler's value is the
reply. A call nothing can answer is refused, saying why: `visit: nothing
installed yet`, `visit: the Installed Application's boot failed: …`, or
`visit: the Installed Application registered no handler for it`.

### Pages that need an update

A page that calls `SecureRandom` (or, on `full`, OpenSSL's key generation or
signing) can't be answered by a query. Expect the Server to answer it by an
update instead, even when your app caught the error and rendered a 500. It
logs `juggalo upgraded GET /path: SecureRandomBlocked` each time.

Rails has already logged the caught error by then, with its cause and template
excerpt (about 1 KB a form view). A gateway query's log is thrown away, but a
replicated call to `http_request` (one that `icp canister call` makes, say)
keeps it. To keep those traces out of the canister log, put the Server's
middleware in Rails' stack:

```ruby
# config/initializers/juggalo_icp.rb
if defined?(JuggaloIcp::QuietQueryTraces) # on the canister, not under `rails s`
  Rails.application.config.middleware.insert_before ActionDispatch::DebugExceptions, JuggaloIcp::QuietQueryTraces
end
```

In a query it sets `env["action_dispatch.debug_exception_log_level"]` to
DEBUG, so the trace is dropped under a production log level. (Rails merges its
configured level into the env before its stack runs, so the Server can't set it
from outside.) The Server then logs one line for every 500 a query answers with
an error Rails or Sinatra caught, other than a refusal:

```
juggalo query GET /books: 500 ActionView::Template::Error: undefined method 'title' (app/views/books/index.html.erb:3)
```

An update's traces are logged as your app configured.

### Just after a boot

For about a second after each install or upgrade, until the canister has
reseeded (ruby_wasm_builder 0.16.0 and later), `SecureRandom` refuses in
updates too, and on `full` so does OpenSSL (0.17.2 and later; in Rails, an
encrypted cookie's IV is such a draw). A request that draws then gets **503 with `Retry-After: 1`**
("the canister has just restarted; try again in a second"), not an error, and
the Server logs `juggalo not yet seeded POST /path: 503, Retry-After 1`.

**When the reseed doesn't come.** If the canister still isn't seeded 30
seconds after its boot, the reseed's `raw_rand` call isn't getting through.
Most often the balance is too close to the freezing threshold for an
outgoing call: an upgrade that grew memory raised the threshold, for example.
From 0.3.10 the 503 then says how long it has waited ("the canister is still
waiting for randomness from the IC, 780 seconds after it restarted; try
again later") and sends `Retry-After: 30`. The log says
`... 503, Retry-After 30 (780s since the boot: the reseed's raw_rand isn't
getting through; ... check icp canister status, and top up)`. The visitor
isn't told about cycles; only the log says that.

The 503 is a reply, so anything your app wrote before it drew is kept.
**Draw before you write.** An action that can't should check `IC.seeded?`
first and answer 503 itself.

### Block Randomness

`SecureRandom` refuses in a query, and `rand` repeats until the next update.
For a value a query may vary by block (a shuffle, a sample):

```ruby
JuggaloIcp.block_random("story", visitor_id) # => 64 hex digits
```

It's HMAC-SHA256(key, `[IC.time, *material].join("\0")`), the key read from
`ENV["BLOCK_RANDOM_KEY"]` (or the name in `block_random_key`); give it 64
random bytes as hex, drawn at install (ruby_wasm_ic_installer's Drawn
Secrets). No key raises `JuggaloIcp::NoBlockRandomKey`. The same block and
material give the same value, so **it is not for secrets**: node operators
can read the key, and a caller who dislikes a value can ask again next block.
It uses the builder's native `IC.hmac_sha256` where it exists
(ruby_wasm_builder 0.17.0 on, every Build: about 0.24 M instructions a
call), else `OpenSSL::HMAC` where OpenSSL is loaded, else the gem's
plain-Ruby SHA-256 (older `minimal` Releases: about 40 M a call). All three
give the same value.

### Logs

Every line the Server writes is one `$stdout.write`, starting `juggalo`, so
it's one canister log record and `grep juggalo` finds them. On a canister
the write carries no trailing newline (the record is the line); on MRI it
does. The boot logs
`juggalo boot rack|app|warm_up|total <n>`, where `n` is instructions on a
canister (the IC's counter, behind `Process::CLOCK_PROCESS_CPUTIME_ID`) and
CPU nanoseconds on MRI. Of requests, the Server logs only a query it
upgrades, an update it answers 503, and a query's caught 500 (above).

### Which method answered: `env["ic.call"]`

The Adapter sets `env["ic.call"]` to `"query"` (from `http_request`) or
`"update"` (from `http_request_update`). The IC keeps no log line, and no
write, from a gateway query, so skip that work there (about 5.7 M instructions
a request in the Rails quickstart). One exception: a replicated call to
`http_request`, such as one `icp canister call` makes, is logged.

```ruby
# A Rack middleware: no request logging in queries.
class QuietQueries
  def initialize(app) = @app = app

  def call(env)
    return @app.call(env) unless env["ic.call"] == "query"

    level = Rails.logger.level
    Rails.logger.level = :warn
    @app.call(env)
  ensure
    Rails.logger.level = level if level
  end
end
```

A query that runs in replicated mode (whose logs the IC does keep) still says
`"query"`: the canister can't tell.

## Carrying the Adapter alone

A canister has no `bundle install`. Carry the gem's files in your Application,
as you carry Rack (`juggalo_icp setup` does this for you):

```bash
gem fetch juggalo_icp && gem unpack juggalo_icp-*.gem
cp -r juggalo_icp-*/lib my_app/vendor/juggalo_icp
```

```ruby
# app.rb
$LOAD_PATH.unshift(File.join(__dir__, "vendor/juggalo_icp"))
require "juggalo_icp"
```

To move to a newer version, unpack it and copy its `lib/` again.

## Declaring and serving the gateway's methods

One word in `ic-interface.rb` declares the
gateway's types and both methods:

```ruby
# ic-interface.rb
http_gateway
```

They are declared as follows:

```ruby
type :HeaderField, Tuple[Text, Text]
type :HttpRequest, record(method: Text, url: Text, headers: Vec[:HeaderField], body: Blob,
                          certificate_version: Opt[Nat16])
type :HttpUpdateRequest, record(method: Text, url: Text, headers: Vec[:HeaderField], body: Blob)
type :HttpResponse, record(status_code: Nat16, headers: Vec[:HeaderField], body: Blob, upgrade: Opt[Bool])

query  :http_request,        takes: [:HttpRequest],       returns: :HttpResponse
update :http_request_update, takes: [:HttpUpdateRequest], returns: :HttpResponse
```

Then hand both to your app (the Server's fence does this for you):

```ruby
# app.rb
APP = ->(env) { [200, { "content-type" => "text/plain" }, ["hello from #{env['PATH_INFO']}"]] }

def http_request(req) = JuggaloIcp.query(APP, req)
def http_request_update(req) = JuggaloIcp.update(APP, req)
```
- **Client-written headers.** The gateway passes the client's headers on
  unchanged, and adds no `x-forwarded-for`, `x-real-ip` or `forwarded`
  of its own. If one arrives, the client wrote it. They reach the app as
  `HTTP_*`, unchecked, so `request.remote_ip` in Rails (which prefers
  `X-Forwarded-For`) is whatever the client says, or `0.0.0.0`. Don't key a
  rate limit or an audit trail on it.
- **The response:** a header whose value is an Array, or lines joined by
  `"\n"` (Rack 3), goes out as one header each, so two `set-cookie` headers
  arrive as two. The body is joined and closed.
- **Upgrades.** The gateway calls `http_request` as a query, and a query keeps
  nothing it writes. So `JuggaloIcp.query` answers only `GET`, `HEAD` and `OPTIONS`
  and upgrades everything else, via `http_request_update` through consensus. 
  A `GET` that writes says so with the response header `x-ic-upgrade` (any value);
  the query upgrades it, and the header is never sent on.
- **`env["ic.call"]`** is `"query"` or `"update"` (above).
- **`rack.input`** is a small reader of its own (`read`, `gets`, `each`,
  `rewind`). For a `StringIO`, as Rack's own servers give, redefine
  `JuggaloIcp.input`:

  ```ruby
  module JuggaloIcp
    def self.input(bytes) = StringIO.new(bytes.b)
  end
  ```

## On the `minimal` Build

Rack and Roda need four libraries `minimal` lacks: `Encoding::UTF_8` and its
two siblings, `date` (only because `time` requires it), `strscan` and
`stringio`. The [`ic_minimal`](../ic_minimal) gem carries pure-Ruby stand-ins
for them, for a `minimal` canister only. `juggalo_icp` itself needs none of them.

The Server requires Rack before it loads `config.ru`, so require the
stand-ins (`ruby_wasm_ic_minimal`) in `app.rb`, above juggalo_icp's fence.

Carry only the files of Rack your routes load, and check every carried file's
magic comment: `minimal` knows only `utf-8`, `us-ascii` and `ascii-8bit` by
those names, and Rack 3.1's `rack/utils.rb` says `# encoding: binary`, which
traps the install. Change that word to `ascii-8bit`.

## Certified responses

The Server certifies nothing itself; ruby_wasm_builder does
(`http_gateway certification: :verified`, from 0.11.0). Its `on_visit: true`
(from 0.12.0) certifies a page when it is first visited, through the Server's
`http_request`: that works on mainnet (confirmed December 2026). Keep a
certified page's reply the same on every render: no `SecureRandom` (it would
be upgraded), no per-reply headers such as `x-request-id` or a new session's
`set-cookie`, and no per-session CSRF tags. Call `IC::HTTP.uncertify` in the
update that changes the page. To certify at boot instead, write
`IC::HTTP.certify "/" if SERVER.state == :booted` below juggalo_icp's fence in
`app.rb`; nothing inside `Server.boot` can, since `http_request` isn't defined
yet.

Without certification, the gateway refuses a plain query's reply on the
certified domain (`<id>.icp0.io`) and serves it on `<id>.raw.icp0.io`; an
upgraded request is served on either.

## Not yet

- File uploads (Tempfile) and streaming responses.

## Development

```bash
bundle install
bundle exec rake        # the specs, on MRI, with no canister
```

The specs run on MRI: the Adapter's envs and responses from gateway records
(`spec/juggalo_icp_spec.rb`), the Server booting rackup files in a temporary
root (`spec/server_spec.rb`), and `setup` on a temporary `app.rb`
(`spec/setup_spec.rb`). The development group carries Rack for them; the gem
itself depends on nothing. What only a
canister behind a real gateway can show is played by
[ruby_wasm_builder](https://gitlab.com/phrug/ruby_wasm_builder)'s suite,
`spec/gems/juggalo_icp_spec.rb`. That spec installs the published gem
and plays the 0.7.0 `rack_adapter` and `roda_on_minimal` Scripts with its
`lib/` in place of the Challenges' own copies.

CI (`.github/workflows/test.yml`) runs the specs on Ruby 3.3, which the Base
Modules carry today, and on 4.0, which ruby_wasm_builder plans to carry
alongside it from 0.18.0. Both must pass. It also runs them on `head`
(ruby/ruby's master), weekly as well as on each push, where a failure is
reported but fails nothing.

MIT licensed.
