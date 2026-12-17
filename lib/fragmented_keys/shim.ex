defmodule FragmentedKeys.Shim do
  @moduledoc """
  Conformance shim for the language-neutral FK TCK (`spec/tck/PROTOCOL.md`, `fk-tck/1`).

  Speaks JSON Lines over stdio. It is test tooling: a thin adapter from protocol
  ops to the library, not a database driver.

  Build the executable with `mix escript.build` (writes `bin/fk-shim`), or run it
  without building via `mix run --no-halt -e 'FragmentedKeys.Shim.main()'` (compile
  first so Mix prints nothing on stdout).

  Redis stores are defined by the runner's `store.use {"kind":"redis",...}` op, so
  no `--redis` flag is required; the flag is accepted and ignored.
  """

  alias FragmentedKeys.{CacheHandler, Configuration, FK2, Error, Key, KeyRing, Metadata, Tag}
  alias FragmentedKeys.CacheHandler.{Memory, Redis}
  alias FragmentedKeys.Shim.Store
  alias FragmentedKeys.Tag.{Constant, Standard}

  @levels %{"fk2" => ["core", "storage", "metadata"], "fk1" => ["core"]}

  @doc "Entry point (escript `main/1`)."
  def main(_args \\ []) do
    {:ok, _} = Application.ensure_all_started(:redix)
    :io.setopts(:standard_io, [:binary, encoding: :latin1])
    loop(fresh_state(nil))
  end

  defp loop(state) do
    case IO.binread(:stdio, :line) do
      :eof -> :ok
      {:error, _} -> :ok
      line -> handle_line(String.trim_trailing(line, "\n"), state)
    end
  end

  defp handle_line("", state), do: loop(state)

  defp handle_line(line, state) do
    case safe_decode(line) do
      {:ok, %{"id" => id, "op" => op} = req} ->
        {reply, state2, stop?} = dispatch(id, op, req, state)
        IO.binwrite(:stdio, [JSON.encode!(reply), "\n"])
        if stop?, do: :ok, else: loop(state2)

      _ ->
        IO.binwrite(:stdio, [JSON.encode!(err(nil, :bad_request, "malformed request")), "\n"])
        loop(state)
    end
  end

  defp safe_decode(line) do
    {:ok, JSON.decode!(line)}
  rescue
    _ -> :error
  end

  defp dispatch(id, "bye", _req, state),
    do: {%{"id" => id, "ok" => true, "result" => nil}, state, true}

  defp dispatch(id, op, req, state) do
    {result, state2} = run(op, req, state)
    {%{"id" => id, "ok" => true, "result" => result}, state2, false}
  rescue
    e in Error -> {err(id, e.code, e.message), state, false}
    e -> {err(id, :internal, Exception.message(e)), state, false}
  catch
    {:shim_error, code, msg} -> {err(id, code, msg), state, false}
  end

  defp err(id, code, msg),
    do: %{
      "id" => id,
      "ok" => false,
      "error" => %{"code" => Atom.to_string(code), "message" => to_string(msg)}
    }

  defp fail(code, msg), do: throw({:shim_error, code, msg})

  # -- state --------------------------------------------------------------------

  defp fresh_state(old) do
    if old do
      Enum.each(old.stores, fn {_n, s} -> stop_store(s) end)
    end

    Configuration.reset()
    Configuration.set_global_prefix("")
    default = Store.new("default", Memory.new())
    Configuration.set_default_cache_handler(default)

    %{profile: :fk2, stores: %{"default" => default}, tags: %{}, keys: %{}, rings: %{}}
    |> tap(fn _ -> Configuration.set_profile(:fk2) end)
  end

  defp stop_store(%Store{inner: inner} = s) do
    case inner do
      %Memory{} = m -> Memory.stop(m)
      %Redis{conn: c} -> Redix.stop(c)
    end

    Store.stop(s)
  catch
    _, _ -> :ok
  end

  # -- ops ----------------------------------------------------------------------

  defp run("hello", _req, st) do
    {%{
       "implementation" => "fragmented-keys-ex",
       "version" => "0.2.0",
       "protocol" => "fk-tck/1",
       "profiles" => @levels,
       "stores" => ["memory", "redis"]
     }, st}
  end

  defp run("reset", _req, st), do: {nil, fresh_state(st)}

  defp run("profile.set", %{"profile" => p}, st) when p in ["fk1", "fk2"] do
    profile = String.to_existing_atom(p)
    Configuration.set_profile(profile)
    {nil, %{st | profile: profile}}
  end

  defp run("profile.set", _, _), do: fail(:bad_request, "profile must be fk1 or fk2")

  defp run("clock.set", req, st) do
    ms =
      case req do
        %{"ms" => ms} when is_integer(ms) ->
          ms

        %{"iso" => iso} when is_binary(iso) ->
          case DateTime.from_iso8601(iso) do
            {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
            _ -> fail(:bad_request, "bad iso time")
          end

        _ ->
          fail(:bad_request, "clock.set needs ms or iso")
      end

    Configuration.set_clock(fn -> ms end)
    {nil, st}
  end

  defp run("config.set", req, st) do
    if is_binary(req["prefix"]), do: Configuration.set_global_prefix(req["prefix"])
    if is_integer(req["epoch"]), do: Configuration.set_epoch(req["epoch"])

    if Map.has_key?(req, "version_ttl_default"),
      do: Configuration.set_version_ttl_default(ttl_val(req["version_ttl_default"]))

    if is_map(req["version_ttl_kinds"]) do
      Configuration.set_version_ttl_kinds(
        Map.new(req["version_ttl_kinds"], fn {k, v} -> {k, ttl_val(v)} end)
      )
    end

    {nil, st}
  end

  # stores
  defp run("store.use", req, st) do
    name = req["name"] || "default"

    inner =
      case req["kind"] do
        "memory" ->
          Memory.new()

        "redis" ->
          flush = Map.get(req, "flush", true)
          if not is_boolean(flush), do: fail(:bad_request, "flush must be boolean")
          [host, port] = String.split(req["addr"] || "", ":")

          {:ok, conn} =
            Redix.start_link(
              host: host,
              port: String.to_integer(port),
              database: req["db"] || 15,
              sync_connect: true
            )

          if flush, do: {:ok, _} = Redix.command(conn, ["FLUSHDB"])
          Redis.new(conn)

        _ ->
          fail(:unsupported, "store kind")
      end

    if old = st.stores[name], do: stop_store(old)
    store = Store.new(name, inner)
    if name == "default", do: Configuration.set_default_cache_handler(store)
    {nil, %{st | stores: Map.put(st.stores, name, store)}}
  end

  defp run("store.set", req, st) do
    CacheHandler.set(store(st, req), req["key"], req["value"], req["ttl_s"])
    {nil, st}
  end

  defp run("store.get", req, st), do: {CacheHandler.get(store(st, req), req["key"]), st}

  defp run("store.get_multi", req, st),
    do: {CacheHandler.get_multi(store(st, req), req["keys"]), st}

  defp run("store.set_nx", req, st),
    do: {CacheHandler.set_nx(store(st, req), req["key"], req["value"], req["ttl_s"]), st}

  defp run("store.incr", req, st) do
    ttl =
      case Map.fetch(req, "ttl_s") do
        :error -> :keep
        {:ok, "none"} -> :none
        {:ok, n} when is_integer(n) -> n
        _ -> fail(:invalid_input, "bad ttl_s")
      end

    {CacheHandler.incr(store(st, req), req["key"], ttl), st}
  end

  defp run("store.raw_get", req, st), do: {CacheHandler.get(store(st, req).inner, req["key"]), st}

  defp run("store.raw_set", req, st) do
    CacheHandler.set(store(st, req).inner, req["key"], req["value"], nil)
    {nil, st}
  end

  defp run("store.raw_ttl", req, st) do
    ttl =
      case store(st, req).inner do
        %Memory{} = m -> Memory.ttl_ms(m, req["key"])
        %Redis{} = r -> Redis.ttl_ms(r, req["key"])
      end

    {ttl, st}
  end

  defp run("store.stats", req, st), do: {Store.stats(store(st, req)), st}

  defp run("store.stats_reset", req, st) do
    case req["handler"] do
      nil -> Enum.each(st.stores, fn {_, s} -> Store.reset_stats(s) end)
      _ -> Store.reset_stats(store(st, req))
    end

    {nil, st}
  end

  defp run("store.fault", req, st) do
    s = store(st, req)
    if not match?(%Memory{}, s.inner), do: fail(:unsupported, "fault injection is memory-only")
    Store.set_down(s, req["down"] == true)
    {nil, st}
  end

  # tags
  defp run("tag.standard", req, st) do
    opts = [profile: st.profile, handler: opt_store(st, req), prefix: req["prefix"]]

    opts =
      if st.profile == :fk1, do: Keyword.put(opts, :version, req["version_text"]), else: opts

    put_tag(st, req["ref"], Standard.new(req["name"], req["instance"] || "", opts))
  end

  defp run("tag.constant", req, st) do
    opts = [profile: st.profile, handler: opt_store(st, req), prefix: req["prefix"]]

    version =
      case st.profile do
        :fk1 -> req["version_text"] || fail(:bad_request, "FK/1 constants need version_text")
        :fk2 -> if Map.has_key?(req, "version"), do: version_param(req["version"]), else: nil
      end

    put_tag(
      st,
      req["ref"],
      Constant.new(req["name"], req["instance"] || "", [{:version, version} | opts])
    )
  end

  defp run("tag.epoch", req, st) do
    if st.profile != :fk2, do: fail(:unsupported, "tag.epoch is FK/2 only")

    version =
      if Map.has_key?(req, "version"),
        do: version_param(req["version"]),
        else: Configuration.get_epoch()

    put_tag(
      st,
      req["ref"],
      Constant.new("epoch", "global", version: version, prefix: req["prefix"], profile: :fk2)
    )
  end

  defp run("tag.version", req, st), do: {to_string(Tag.get_tag_version(tag(st, req))), st}

  defp run("tag.increment", req, st) do
    fk2_only!(st)
    {to_string(FK2.increment(tag(st, req), ttl_opt(req))), st}
  end

  defp run("tag.reset", req, st) do
    fk2_only!(st)
    {to_string(FK2.reset(tag(st, req), ttl_opt(req))), st}
  end

  defp run("tag.seed", req, st) do
    fk2_only!(st)
    t = tag(st, req)

    if is_binary(req["plant"]) do
      d = %{name: t.tag, instance: t.instance, prefix: t.prefix}
      h = t.handler || Configuration.get_default_cache_handler()
      inner = if match?(%Store{}, h), do: h.inner, else: h
      CacheHandler.set(inner, "fk2:v:" <> FK2.render(d), req["plant"], nil)
    end

    {to_string(FK2.seed_tag(t)), st}
  end

  defp run("tag.increment_parallel", req, st) do
    t = tag(st, req)

    results =
      1..req["workers"]
      |> Task.async_stream(
        fn _ -> Enum.each(1..req["times"], fn _ -> FK2.increment(t) end) end,
        max_concurrency: req["workers"],
        timeout: 60_000
      )
      |> Enum.to_list()

    case Enum.find(results, &match?({:exit, _}, &1)) do
      {:exit, reason} -> fail(:internal, inspect(reason))
      nil -> {nil, st}
    end
  end

  defp run("tag.version_parallel", req, st) do
    t = tag(st, req)

    versions =
      1..req["workers"]
      |> Task.async_stream(fn _ -> FK2.version(t) end,
        max_concurrency: req["workers"],
        timeout: 60_000
      )
      |> Enum.map(fn {:ok, v} -> v end)

    {%{"distinct" => versions |> Enum.uniq() |> length()}, st}
  end

  # keys and rings
  defp run("key.new", req, st) do
    tags = Enum.map(req["tags"] || [], &fetch_ref(st.tags, &1, "tag"))
    key = Key.new(req["name"], tags, group_id: req["group"] || "", profile: st.profile)
    {%{}, %{st | keys: Map.put(st.keys, req["ref"], key)}}
  end

  defp run("key.raw", req, st), do: {Key.get_key_str(key(st, req), false), st}
  defp run("key.digest", req, st), do: {Key.get_key_str(key(st, req)), st}

  defp run("key.vtags", req, st) do
    fk2_only!(st)
    {vtags, surrogates} = key(st, req) |> Key.resolve_tags() |> FK2.vtags()
    {%{"vtags" => vtags, "surrogate_keys" => surrogates}, st}
  end

  defp run("ring.define", req, st) do
    fk2_only!(st)
    ring = %{name: req["name"], defaults: req["defaults"] || %{}, specs: req["tags"] || []}
    # Validate now (duplicate names, empty names) so errors surface at define time.
    _ = build_ring(ring, st)
    {%{}, %{st | rings: Map.put(st.rings, req["ring"], ring)}}
  end

  defp run("ring.key", req, st) do
    fk2_only!(st)
    ring = fetch_ref(st.rings, req["ring"], "ring")
    {kr, key_name} = build_ring(ring, st)
    key = KeyRing.get_key_obj(kr, key_name, req["instances"] || %{}, group_id: req["group"] || "")
    {%{}, %{st | keys: Map.put(st.keys, req["ref"], key)}}
  end

  # metadata
  defp run("meta.put", req, st) do
    key = fetch_ref(st.keys, req["key"], "key")

    digest =
      Metadata.put(key, store(st, req), req["value"],
        origin_request_id: req["origin_request_id"],
        ttl: req["ttl_s"]
      )

    {%{"digest" => digest}, st}
  end

  defp run("meta.get", req, st) do
    keys = Enum.map(req["keys"], &fetch_ref(st.keys, &1, "key"))

    out =
      store(st, req)
      |> Metadata.get(keys)
      |> Enum.map(fn %{value: v, meta: m} ->
        %{"value" => v, "meta" => m && Map.new(m, fn {k, val} -> {Atom.to_string(k), val} end)}
      end)

    {out, st}
  end

  defp run(op, _req, _st), do: fail(:unsupported, "op #{op}")

  # -- helpers ------------------------------------------------------------------

  defp fk2_only!(%{profile: :fk2}), do: :ok
  defp fk2_only!(_), do: fail(:unsupported, "op is FK/2 only")

  defp put_tag(st, ref, tag) do
    {%{"rendered" => Tag.get_tag_name(tag)}, %{st | tags: Map.put(st.tags, ref, tag)}}
  end

  defp tag(st, req), do: fetch_ref(st.tags, req["tag"], "tag")
  defp key(st, req), do: fetch_ref(st.keys, req["key"], "key")

  defp fetch_ref(map, ref, what) do
    case Map.fetch(map, ref) do
      {:ok, v} -> v
      :error -> fail(:unknown_ref, "unknown #{what} #{inspect(ref)}")
    end
  end

  defp store(st, req), do: fetch_ref(st.stores, req["handler"] || "default", "handler")

  defp opt_store(st, req) do
    case req["handler"] do
      nil -> nil
      name -> fetch_ref(st.stores, name, "handler")
    end
  end

  defp ttl_val("none"), do: :none
  defp ttl_val(n) when is_integer(n) and n > 0, do: n
  defp ttl_val(_), do: fail(:invalid_input, "bad ttl")

  defp ttl_opt(req) do
    case Map.fetch(req, "ttl") do
      :error -> []
      {:ok, nil} -> []
      {:ok, v} -> [ttl: ttl_val(v)]
    end
  end

  # Versions in params: JSON integer or canonical int64 string; floats are invalid_input.
  defp version_param(v) when is_integer(v) do
    case FK2.parse_version(Integer.to_string(v)) do
      {:ok, n} -> n
      :error -> fail(:invalid_input, "version out of int64 range")
    end
  end

  defp version_param(v) when is_binary(v) do
    case FK2.parse_version(v) do
      {:ok, n} -> n
      :error -> fail(:invalid_input, "bad version #{inspect(v)}")
    end
  end

  defp version_param(_), do: fail(:invalid_input, "bad version")

  defp build_ring(%{name: name, defaults: defaults, specs: specs}, st) do
    kr =
      KeyRing.new(
        profile: :fk2,
        cache_handlers: st.stores,
        default_cache_handler: defaults["handler"],
        default_prefix: defaults["prefix"]
      )

    params =
      Enum.map(specs, fn s ->
        %{
          "tag" => s["name"],
          "type" => s["kind"] || "standard",
          "instance" => s["instance"],
          "version" => if(Map.has_key?(s, "version"), do: version_param(s["version"])),
          "prefix" => s["prefix"],
          "cache_handler" => s["handler"]
        }
        |> Enum.reject(fn {_, v} -> is_nil(v) end)
        |> Map.new()
      end)

    {KeyRing.define_key(kr, name, params), name}
  end
end
