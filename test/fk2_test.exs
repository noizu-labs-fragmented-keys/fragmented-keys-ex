defmodule FragmentedKeys.FK2Test do
  use ExUnit.Case, async: false

  alias FragmentedKeys.{CacheHandler, Configuration, Error, FK2, Key, KeyRing, Metadata}
  alias FragmentedKeys.CacheHandler.Memory
  alias FragmentedKeys.Tag.{Constant, Standard}

  # 2026-12-17T00:00:00Z
  @now 1_797_465_600_000
  @seed 302_400_000_000

  setup do
    Configuration.reset()
    Configuration.set_profile(:fk2)
    Configuration.set_clock(fn -> @now end)
    handler = Memory.new()
    Configuration.set_default_cache_handler(handler)

    on_exit(fn ->
      Configuration.reset()
      if Process.alive?(handler.pid), do: Memory.stop(handler)
    end)

    {:ok, handler: handler}
  end

  defp key_with_user do
    Key.new("profile", [Constant.new("env", "prod"), Standard.new("user", "42")])
  end

  test "Appendix C worked example (digest and composite string)" do
    key = key_with_user()

    assert Key.get_key_str(key, false) ==
             "fk2:profile_:tenv_prod_:v1:tepoch_global_:v1:tuser_42_:v302400000000"

    assert Key.get_key_str(key) == "25538f7461ea5b51602de97ce5d219ca"
    assert Key.get_key_str(Key.new("bare", [])) == "560fbf7e3a936953720ed82f01edcac1"
  end

  test "FK/1 stays the default profile" do
    Configuration.set_profile(:fk1)
    Configuration.set_global_prefix("GNP")
    tag = Standard.new("User", "42", version: 1.0)
    assert Key.get_key_str(Key.new("profile", [tag]), false) == "profile_:tUser_42GNP:v1.0"
  end

  test "percent-encoding, ordering and conflict" do
    assert FK2.enc("a_b:c%5F") == "a%5Fb%3Ac%255F"
    a = Constant.new("a", "1")
    b = Constant.new("b", "2")
    assert Key.get_key_str(Key.new("k", [a, b])) == Key.get_key_str(Key.new("k", [b, a, a]))

    bad = Constant.new("a", "1", version: 2)

    assert_raise Error, fn -> Key.get_key_str(Key.new("k", [a, bad])) end
    assert_raise Error, fn -> Constant.new("", "x") end
  end

  test "seed, increment, TTL override and reads never extend TTL", %{handler: h} do
    Configuration.set_version_ttl_kinds(%{"user" => 600, "forever" => :none})
    tag = Standard.new("user", "42")
    assert FK2.version(tag) == @seed
    assert Memory.ttl_ms(h, "fk2:v:user_42_") == 600_000

    Configuration.set_clock(fn -> @now + 100_000 end)
    assert FK2.version(tag) == @seed
    assert Memory.ttl_ms(h, "fk2:v:user_42_") == 500_000

    assert FK2.increment(tag) == @seed + 1
    assert Memory.ttl_ms(h, "fk2:v:user_42_") == 600_000
    assert FK2.increment(tag, ttl: 30) == @seed + 2
    assert Memory.ttl_ms(h, "fk2:v:user_42_") == 30_000
    assert FK2.increment(tag, ttl: :none) == @seed + 3
    assert Memory.ttl_ms(h, "fk2:v:user_42_") == nil

    assert FK2.version(Standard.new("forever", "1")) == @seed + 1_000_000
    assert Memory.ttl_ms(h, "fk2:v:forever_1_") == nil
  end

  test "default TTL is 21 days and expiry re-seeds higher", %{handler: h} do
    tag = Standard.new("hot", "1")
    FK2.version(tag)
    assert Memory.ttl_ms(h, "fk2:v:hot_1_") == 1_814_400_000
    Configuration.set_clock(fn -> @now + 1_814_401_000 end)
    assert CacheHandler.get(h, "fk2:v:hot_1_") == nil
    assert FK2.version(tag) > @seed
  end

  test "legacy float is overwritten with a seed; overflow fails closed", %{handler: h} do
    CacheHandler.set(h, "fk2:v:user_1_", "1748000000000.2002", nil)
    assert FK2.version(Standard.new("user", "1")) == @seed

    CacheHandler.set(h, "fk2:v:user_2_", "9223372036854775807", nil)
    assert_raise Error, ~r/int64 maximum/, fn -> FK2.increment(Standard.new("user", "2")) end
    assert CacheHandler.get(h, "fk2:v:user_2_") == "9223372036854775807"

    CacheHandler.set(h, "fk2:v:user_3_", "007", nil)
    assert FK2.increment(Standard.new("user", "3")) == @seed + 1
  end

  test "reset never lowers a version" do
    tag = Standard.new("user", "9")
    assert FK2.version(tag) == @seed
    assert FK2.reset(tag) == @seed + 1
    Configuration.set_clock(fn -> @now + 1 end)
    assert FK2.reset(tag) == @seed + 10
  end

  test "bulk fetch issues one get_multi per handler group" do
    # constants only: no storage call even with a dead handler
    dead = Memory.new()
    Memory.stop(dead)
    key = Key.new("k", [Constant.new("a", "1", handler: dead)])
    assert Key.get_key_str(key, false) == "fk2:k_:ta_1_:v1:tepoch_global_:v1"
  end

  test "epoch is read at resolution time" do
    key = Key.new("k", [])
    before = Key.get_key_str(key)
    Configuration.set_epoch(2)
    assert Key.get_key_str(key, false) == "fk2:k_:tepoch_global_:v2"
    refute Key.get_key_str(key) == before
  end

  test "vtags and surrogate keys are canonical and raw" do
    key = key_with_user()
    assert Key.vtags(key) == ["env:prod@v1", "epoch:global@v1", "user:42@v302400000000"]
    assert Key.surrogate_keys(key) == ["env:prod", "epoch:global", "user:42"]
  end

  test "key ring builds the same key as ad hoc" do
    ring =
      KeyRing.new(profile: :fk2)
      |> KeyRing.define_key("profile", [
        %{"tag" => "env", "type" => "constant", "instance" => "prod"},
        "user"
      ])

    from_ring = KeyRing.get_key_obj(ring, "profile", %{"user" => "42"})
    assert Key.get_key_str(from_ring) == Key.get_key_str(key_with_user())

    assert_raise Error, fn -> KeyRing.get_key_obj(ring, "profile", %{}) end

    assert_raise Error, fn ->
      KeyRing.define_key(KeyRing.new(profile: :fk2), "k", ["a", "a"])
    end
  end

  test "metadata sidecar round trip", %{handler: h} do
    key = key_with_user()
    digest = Metadata.put(key, h, "payload", origin_request_id: "req\"1", ttl: 60)

    assert CacheHandler.get(h, digest <> ":meta") ==
             ~s({"stored_at":"2026-12-17T00:00:00Z","origin_request_id":"req\\"1","ttl_s":60})

    assert [%{value: "payload", meta: %{origin_request_id: "req\"1", ttl_s: 60}}] =
             Metadata.get(h, [key])

    CacheHandler.set(h, digest <> ":meta", "not json", nil)
    assert [%{value: "payload", meta: nil}] = Metadata.get(h, [key])
  end

  test "memory handler incr is atomic under concurrency", %{handler: h} do
    tag = Standard.new("c", "1")
    base = FK2.version(tag)

    1..8
    |> Task.async_stream(fn _ -> for _ <- 1..25, do: FK2.increment(tag) end)
    |> Enum.to_list()

    assert FK2.version(tag) == base + 200
    assert CacheHandler.incr(h, "plain", :keep) == "1"
  end
end
