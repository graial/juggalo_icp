# juggalo_icp

This rack-based gem is being evolved into a production server designed and 
optimized for the Internet Computer on-chain runtime.

check it out in action via Philippine Ruby Users' Group's quickstarts:
Roda - https://gitlab.com/phrug/phrug-icp-demo
Rails - https://gitlab.com/phrug/phrug-icp-demo-rails

Serve a [Rack](https://github.com/rack/rack) app from a Ruby canister on the
Internet Computer, through the IC HTTP gateway. For canisters packed by
[ruby_wasm_builder](https://gitlab.com/phrug/ruby_wasm_builder) from 0.7.0.

Pure Ruby, no dependencies. It works the same on the `minimal` and `full`
Builds: it names no standard library, no C extension and no `Encoding`
constant.

## Carrying it

A canister has no `bundle install`. Carry the gem's files in your Application,
as you carry Rack:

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

From ruby_wasm_builder 0.8.0, one word in `ic-interface.rb` declares the
gateway's types and both methods:

```ruby
# ic-interface.rb
http_gateway
```

On 0.7.0, write them out (this is what the word declares):

```ruby
type :HeaderField, Tuple[Text, Text]
type :HttpRequest, record(method: Text, url: Text, headers: Vec[:HeaderField], body: Blob,
                          certificate_version: Opt[Nat16])
type :HttpUpdateRequest, record(method: Text, url: Text, headers: Vec[:HeaderField], body: Blob)
type :HttpResponse, record(status_code: Nat16, headers: Vec[:HeaderField], body: Blob, upgrade: Opt[Bool])

query  :http_request,        takes: [:HttpRequest],       returns: :HttpResponse
update :http_request_update, takes: [:HttpUpdateRequest], returns: :HttpResponse
```

Then hand both to your app:

```ruby
# app.rb
APP = ->(env) { [200, { "content-type" => "text/plain" }, ["hello from #{env['PATH_INFO']}"]] }

def http_request(req) = JuggaloIcp.query(APP, req)
def http_request_update(req) = JuggaloIcp.update(APP, req)
```

## What it does

- **The env:** `REQUEST_METHOD`, `PATH_INFO`, `QUERY_STRING`, every header as
  `HTTP_*` (`CONTENT_TYPE` as Rack names it), a repeated header joined with
  `, `, and `rack.input` over the body. The rest is built from what the
  gateway actually hands the canister, not from what a client could write:
  - `CONTENT_LENGTH` is the body's size in bytes, whatever `content-length`
    the client sent or didn't send. A body arrives whole, and the gateway
    passes `content-length` on only if the client set it. It's unset for an
    empty body.
  - `SERVER_NAME`, `SERVER_PORT` and `rack.url_scheme` come from `host`.
    `localhost`, `*.localhost` and loopback (`127.0.0.1`, `[::1]`) give
    `http` on the port written there, so `<id>.localhost:8000` builds full
    URLs that work locally. Any other host gives `https` on 443.
    `x-forwarded-proto` and `x-forwarded-port` are never read: no gateway
    sets them, and the gateway's cache doesn't key on them.
  - `REMOTE_ADDR` is `0.0.0.0`. No client address reaches a canister.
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
  and asks the gateway to upgrade everything else, which then calls
  `http_request_update` through consensus. A `GET` that writes says so with the
  response header `x-ic-upgrade` (any value); the query upgrades it, and the
  header is never sent on.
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

Carry only the files of Rack your routes load, and check every carried file's
magic comment: `minimal` knows only `utf-8`, `us-ascii` and `ascii-8bit` by
those names, and Rack 3.1's `rack/utils.rb` says `# encoding: binary`, which
traps the install. Change that word to `ascii-8bit`.

## Not yet

- **Certified responses.** Until the canister certifies its replies, the
  gateway refuses a plain query's reply on the certified domain
  (`<id>.icp0.io`) and serves it on `<id>.raw.icp0.io`. An upgraded request is
  served on either. So a public page is served raw, or by upgrading every
  `GET` (one update per page view).
- File uploads (Tempfile) and streaming responses.

## Development

```bash
bundle install
bundle exec rake        # the specs, on MRI, with no canister
```

The specs build envs and responses from gateway records on MRI. What only a
canister behind a real gateway can show is played by
[ruby_wasm_builder](https://gitlab.com/phrug/ruby_wasm_builder)'s suite,
`spec/gems/juggalo_icp_spec.rb`. That spec installs the published gem
and plays the 0.7.0 `rack_adapter` and `roda_on_minimal` Scripts with its
`lib/` in place of the Challenges' own copies.

MIT licensed.
