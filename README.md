# FragmentedKeys

Fragmented Key Management and Invalidation Library for Elixir.

Compose cache keys from multiple independently versioned "tags". When a tag
version increments, all dependent cache keys produce different hashes — no
bulk deletes needed.

Elixir port of [fragmented-keys-py](https://github.com/noizu-labs/fragmented-keys-py).

## Installation

Add `fragmented_keys` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:fragmented_keys, "~> 0.1.0"}
  ]
end
```

For Redis support, also add `:redix`:

```elixir
{:redix, "~> 1.5"}
```

## Quick Start

```elixir
# Set up a cache handler
handler = FragmentedKeys.CacheHandler.Memory.new()
FragmentedKeys.Configuration.set_default_cache_handler(handler)

# Create tags
tag_user = FragmentedKeys.Tag.Standard.new("User", "42")
tag_city = FragmentedKeys.Tag.Standard.new("City", "chicago")

# Build a composite cache key
key = FragmentedKeys.Key.new("Dashboard", [tag_user, tag_city])
key_str = FragmentedKeys.Key.get_key_str(key)
# => "a1b2c3..." (MD5 hex digest)

# Increment a tag to invalidate all dependent keys
FragmentedKeys.Tag.increment(tag_user)

# New keys with the same identity will now produce a different hash
tag_user2 = FragmentedKeys.Tag.Standard.new("User", "42")
key2 = FragmentedKeys.Key.new("Dashboard", [tag_user2, tag_city])
FragmentedKeys.Key.get_key_str(key2) != key_str
# => true
```

## Using KeyRing

`KeyRing` provides a template factory for defining reusable key patterns:

```elixir
ring = FragmentedKeys.KeyRing.new(
  cache_handlers: %{"memory" => handler},
  default_cache_handler: "memory"
)

# Define a key template with tag parameters
ring = FragmentedKeys.KeyRing.define_key(ring, "Users", ["universe", "planet", "city"])

# Create a key from the template
key_obj = FragmentedKeys.KeyRing.get_key_obj(ring, "Users", ["MilkyWay", "Earth", "Chicago"])
key_str = FragmentedKeys.Key.get_key_str(key_obj)
```

### Constant Tags

Use constant tags for fixed values that should never change:

```elixir
ring = FragmentedKeys.KeyRing.new(
  global_tag_options: %{"site" => %{"type" => "constant", "version" => 1.0}},
  cache_handlers: %{"memory" => handler},
  default_cache_handler: "memory"
)
```

### Per-Tag Handler Overrides

Different tags can use different cache backends:

```elixir
ring = FragmentedKeys.KeyRing.define_key(ring, "Mixed", [
  "user",
  %{"tag" => "city", "cache_handler" => "alt"}
])
```

## FK/2 profile (FK-SPEC 2.0)

FK/1 (the behaviour above) stays the default. FK/2 is opt-in: int64 versions seeded
with set-if-absent, atomic increment, canonical tag order, percent-encoded
composite string with the `fk2:` marker, an implicit epoch tag, lowercase MD5, a
version-key TTL policy and a metadata sidecar. Keys derived under FK/2 never equal
FK/1 keys, so switching a keyspace is one global miss.

Select it process-wide, or per key, key ring or tag:

```elixir
alias FragmentedKeys.{Configuration, FK2, Key, KeyRing}
alias FragmentedKeys.Tag.Standard

Configuration.set_profile(:fk2)                      # process-wide
Configuration.set_default_cache_handler(FragmentedKeys.CacheHandler.Memory.new())

tag = Standard.new("user", "42")                     # or profile: :fk2 per tag
key = Key.new("profile", [tag])                      # or profile: :fk2 per key
Key.get_key_str(key)                                 # MD5 digest
Key.vtags(key)                                       # ["epoch:global@v1", "user:42@v..."]

ring = KeyRing.new(profile: :fk2, default_prefix: "GNP")
```

Increment and reset take an optional TTL override (seconds, or `:none`):

```elixir
FK2.increment(tag)                # policy TTL; returns the new integer version
FK2.increment(tag, ttl: 30)       # 30 s for this write only
FK2.reset(tag, ttl: :none)        # never lowers the version; removes the TTL
```

TTL policy (spec 13.8) is plain in-process configuration:

```elixir
Configuration.set_version_ttl_default(1_814_400)                 # 21 days, or :none
Configuration.set_version_ttl_kinds(%{"zebra" => :none, "user.mustache" => 1440})
Configuration.set_epoch(2)                                       # busts every key
Configuration.set_clock(fn -> System.system_time(:millisecond) end)  # injectable
```

FK/2 failures raise `FragmentedKeys.Error` with a `:code` (`:backend_unavailable`,
`:conflict`, `:overflow`, `:invalid_input`, ...). Handlers: `Memory` (Agent; honours
the injectable clock; every op atomic) and `Redis` (`SET NX PX`, a Lua `EVAL` for
atomic `INCR` + `PEXPIRE`/`PERSIST`, `MGET`, `MULTI` for `set_multi`). Metadata
sidecars: `FragmentedKeys.Metadata.put/4` and `get/2` (needs Elixir 1.18+ on OTP 27+
for the stdlib `JSON` module).

### Conformance

The shim `FragmentedKeys.Shim` speaks the FK TCK protocol over stdio:

```sh
mix escript.build                                     # writes bin/fk-shim
scripts/tck.sh ../fragmented-keys 127.0.0.1:6403      # builds the runner, runs memory + redis
```

## How It Works

1. Each **tag** (e.g., `User:42`, `City:chicago`) has a version stored in a cache backend
2. A **key** composes multiple tags into a single cache key by hashing the concatenation of all tag names and versions
3. When a tag's version is incremented, any key that includes that tag will resolve to a different hash
4. Old cache entries expire naturally via TTL — no explicit deletion required

## Cache Handlers

- `FragmentedKeys.CacheHandler.Memory` — Agent-backed in-memory store (testing/development)
- `FragmentedKeys.CacheHandler.Redis` — Redis backend via Redix (production)

## License

MIT — see [LICENSE](LICENSE).
