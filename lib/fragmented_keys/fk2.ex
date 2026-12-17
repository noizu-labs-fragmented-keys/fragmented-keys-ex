defmodule FragmentedKeys.FK2 do
  @moduledoc """
  The FK/2 profile (FK-SPEC 2.0): canonical derivation and tag-version storage.

  This module holds the pure derivation (encoding, canonical order, composite
  string) and the storage protocol (seed, bulk fetch, atomic increment, reset,
  legacy reader). `FragmentedKeys.Key`, `FragmentedKeys.Tag` and
  `FragmentedKeys.KeyRing` dispatch here when their profile is `:fk2`.

  All failures raise `FragmentedKeys.Error`.
  """

  alias FragmentedKeys.{CacheHandler, Configuration, Error}
  alias FragmentedKeys.Tag.{Constant, Standard}

  @epoch_ms 1_767_225_600_000
  @int64_max 9_223_372_036_854_775_807
  @int64_min -9_223_372_036_854_775_808

  @type resolved :: %{
          kind: :standard | :constant,
          name: String.t(),
          instance: String.t(),
          prefix: String.t(),
          version: integer()
        }

  # -- text / encoding (spec 7) ------------------------------------------------

  @doc "Percent-encode `%`, `_` and `:` (uppercase hex, single pass). Raises on non-UTF-8."
  @spec enc(String.t()) :: String.t()
  def enc(text) do
    check_text!(text)
    for <<c <- text>>, into: "", do: encode_byte(c)
  end

  defp encode_byte(?%), do: "%25"
  defp encode_byte(?_), do: "%5F"
  defp encode_byte(?:), do: "%3A"
  defp encode_byte(c), do: <<c>>

  defp check_text!(text) do
    unless is_binary(text) and String.valid?(text) do
      Error.raise!(:invalid_input, "free text must be well-formed UTF-8")
    end

    :ok
  end

  @doc "Rendered tag name `enc(name)_enc(instance)_enc(prefix)` (spec 4.4)."
  def render(%{name: n, instance: i, prefix: p}), do: enc(n) <> "_" <> enc(i) <> "_" <> enc(p)

  def render(%{tag: n, instance: i, prefix: p}), do: render(%{name: n, instance: i, prefix: p})

  # -- versions (spec 5) -------------------------------------------------------

  @doc "Parse a canonical int64 version text. `{:ok, int}` or `:error`."
  @spec parse_version(term()) :: {:ok, integer()} | :error
  def parse_version(raw) when is_binary(raw) do
    if Regex.match?(~r/\A(?:0|-?[1-9][0-9]*)\z/, raw) do
      n = String.to_integer(raw)
      if n >= @int64_min and n <= @int64_max, do: {:ok, n}, else: :error
    else
      :error
    end
  end

  def parse_version(_), do: :error

  @doc "Seed for a clock reading (spec 5.4)."
  def seed(now_ms), do: (now_ms - @epoch_ms) * 10

  defp seed_now, do: seed(Configuration.now_ms())

  # -- tag descriptors and canonical order (spec 4, 6, 12) --------------------

  defp describe(%Constant{} = t) do
    %{
      kind: :constant,
      name: t.tag,
      instance: t.instance,
      prefix: t.prefix,
      version: const_version(t.version),
      tag: t
    }
  end

  defp describe(%Standard{} = t) do
    %{kind: :standard, name: t.tag, instance: t.instance, prefix: t.prefix, version: nil, tag: t}
  end

  defp const_version(nil), do: 1

  defp const_version(v) when is_integer(v) and v >= @int64_min and v <= @int64_max, do: v

  defp const_version(v) when is_binary(v) do
    case parse_version(v) do
      {:ok, n} -> n
      :error -> Error.raise!(:invalid_input, "bad constant version #{inspect(v)}")
    end
  end

  defp const_version(v), do: Error.raise!(:invalid_input, "bad constant version #{inspect(v)}")

  @doc "Raise `:invalid_input` unless `name` is a non-empty well-formed UTF-8 string."
  def validate_name!(name) do
    check_text!(name)
    if name == "", do: Error.raise!(:invalid_input, "name must be non-empty")
    :ok
  end

  defp validate!(%{name: name, instance: inst, prefix: prefix}) do
    check_text!(name)
    check_text!(inst)
    check_text!(prefix)
    if name == "", do: Error.raise!(:invalid_input, "tag name must be non-empty")
    :ok
  end

  @doc """
  Canonical tag list: implicit epoch added (12.1), sorted by raw
  `(name, instance, prefix)` (6.2), de-duplicated (6.3).
  """
  def canonical(tags, epoch_prefix \\ nil) do
    descs = Enum.map(tags, &describe/1)

    descs =
      if Enum.any?(descs, &(&1.name == "epoch" and &1.instance == "global")) do
        descs
      else
        epoch = %{
          kind: :constant,
          name: "epoch",
          instance: "global",
          prefix: epoch_prefix || Configuration.get_prefix(:fk2),
          version: Configuration.get_epoch(),
          tag: nil
        }

        [epoch | descs]
      end

    Enum.each(descs, &validate!/1)

    descs
    |> Enum.sort_by(&{&1.name, &1.instance, &1.prefix})
    |> dedupe()
  end

  defp dedupe(sorted) do
    sorted
    |> Enum.reduce([], fn d, acc ->
      case acc do
        [prev | rest] ->
          if same_identity?(prev, d), do: [merge!(prev, d) | rest], else: [d | acc]

        [] ->
          [d]
      end
    end)
    |> Enum.reverse()
  end

  defp same_identity?(a, b), do: {a.name, a.instance, a.prefix} == {b.name, b.instance, b.prefix}

  defp merge!(a, b) do
    cond do
      a.kind != b.kind ->
        Error.raise!(:conflict, "tag #{inspect(a.name)} given as both standard and constant")

      a.kind == :constant and a.version != b.version ->
        Error.raise!(:conflict, "constant tag #{inspect(a.name)} given with differing versions")

      true ->
        a
    end
  end

  # -- resolution (spec 13.6) --------------------------------------------------

  @doc """
  Resolve a tag list to its canonical resolved form, one `get_multi` per handler
  group (constants never touch storage).
  """
  @spec resolve([struct()], String.t() | nil) :: [resolved()]
  def resolve(tags, epoch_prefix \\ nil) do
    canon = canonical(tags, epoch_prefix)

    pending =
      for {%{kind: :standard} = d, i} <- Enum.with_index(canon), not pinned?(d), do: {i, d}

    fetched =
      pending
      |> group_by_handler()
      |> Enum.flat_map(fn {handler, entries} ->
        keys = Enum.map(entries, fn {_i, d} -> version_key(d) end)
        got = CacheHandler.get_multi(handler, keys)

        Enum.map(entries, fn {i, d} ->
          vkey = version_key(d)

          version =
            case parse_version(Map.get(got, vkey)) do
              {:ok, v} -> v
              :error -> read_version(handler, d)
            end

          {i, version}
        end)
      end)
      |> Map.new()

    canon
    |> Enum.with_index()
    |> Enum.map(fn {d, i} ->
      version =
        cond do
          d.kind == :constant -> d.version
          pinned?(d) -> d.tag.version
          true -> Map.fetch!(fetched, i)
        end

      Map.take(%{d | version: version}, [:kind, :name, :instance, :prefix, :version])
    end)
  end

  defp pinned?(%{tag: %Standard{version: v}}) when is_integer(v), do: true
  defp pinned?(_), do: false

  # Group by handler group name, keeping canonical order within and across groups.
  defp group_by_handler(entries) do
    entries
    |> Enum.reduce([], fn {_i, d} = entry, acc ->
      handler = handler_for(d.tag)
      group = CacheHandler.group_name(handler)

      case List.keyfind(acc, group, 0) do
        nil -> acc ++ [{group, handler, [entry]}]
        {^group, h, es} -> List.keyreplace(acc, group, 0, {group, h, es ++ [entry]})
      end
    end)
    |> Enum.map(fn {_g, h, es} -> {h, es} end)
  end

  defp handler_for(%{handler: nil}), do: strict(Configuration.get_default_cache_handler())
  defp handler_for(%{handler: h}), do: strict(h)

  defp strict(h), do: CacheHandler.strict(h)

  defp version_key(d), do: "fk2:v:" <> render(d)

  # -- composite string / vtags (spec 8, 10) -----------------------------------

  @doc "Composite string for a key name, group id and resolved tags."
  def composite(name, group, resolved) do
    check_text!(name)
    check_text!(group)
    if name == "", do: Error.raise!(:invalid_input, "key name must be non-empty")

    fields =
      Enum.map_join(resolved, fn r ->
        ":t" <> render(r) <> ":v" <> Integer.to_string(r.version)
      end)

    "fk2:" <> enc(name) <> "_" <> enc(group) <> fields
  end

  @doc "Lowercase MD5 hex digest of a composite string (spec 9)."
  def digest(composite), do: :crypto.hash(:md5, composite) |> Base.encode16(case: :lower)

  @doc "`{vtags, surrogate_keys}` for resolved tags (spec 10)."
  def vtags(resolved) do
    {
      Enum.map(
        resolved,
        &(&1.name <> ":" <> &1.instance <> "@v" <> Integer.to_string(&1.version))
      ),
      Enum.map(resolved, &(&1.name <> ":" <> &1.instance))
    }
  end

  # -- storage: single version, seed, legacy (spec 13.3, 13.5) -----------------

  @doc "Current version of a tag (spec 13.3). Constants return their fixed version."
  @spec version(struct()) :: integer()
  def version(%Constant{} = t), do: describe(t).version
  def version(%Standard{version: v}) when is_integer(v), do: v

  def version(%Standard{} = t) do
    d = describe(t)
    validate!(d)
    read_version(handler_for(t), d)
  end

  defp read_version(handler, d) do
    vkey = version_key(d)
    ttl = effective_ttl(d.name, nil)

    case CacheHandler.get(handler, vkey) do
      nil ->
        seed_and_read(handler, vkey, ttl)

      raw ->
        case parse_version(raw) do
          {:ok, v} -> v
          :error -> legacy_overwrite(handler, vkey, ttl)
        end
    end
  end

  @doc """
  Run only the seeding step of 13.3 (`set_nx` seed, then read back) and return the
  resulting version.
  """
  def seed_tag(%Standard{} = t) do
    d = describe(t)
    validate!(d)
    seed_and_read(handler_for(t), version_key(d), effective_ttl(d.name, nil))
  end

  defp seed_and_read(handler, vkey, ttl) do
    CacheHandler.set_nx(handler, vkey, Integer.to_string(seed_now()), ttl)

    case CacheHandler.get(handler, vkey) do
      nil ->
        Error.raise!(:backend_unavailable, "version key #{inspect(vkey)} vanished after seeding")

      raw ->
        case parse_version(raw) do
          {:ok, v} -> v
          :error -> legacy_overwrite(handler, vkey, ttl)
        end
    end
  end

  # Legacy reader rule: treat as absent, overwrite with a fresh seed (plain set), read back.
  defp legacy_overwrite(handler, vkey, ttl) do
    CacheHandler.set(handler, vkey, Integer.to_string(seed_now()), ttl)

    case parse_version(CacheHandler.get(handler, vkey)) do
      {:ok, v} ->
        v

      :error ->
        Error.raise!(
          :backend_unavailable,
          "version key #{inspect(vkey)} unreadable after overwrite"
        )
    end
  end

  # -- storage: TTL policy (spec 13.8) -----------------------------------------

  # Returns seconds, or nil for "no expiry". `override` is nil (use policy), :none or seconds.
  defp effective_ttl(name, override) do
    case override do
      nil ->
        case Configuration.version_ttl(name) do
          :none -> nil
          secs -> secs
        end

      :none ->
        nil

      secs when is_integer(secs) and secs > 0 ->
        secs

      other ->
        Error.raise!(
          :invalid_input,
          "bad ttl #{inspect(other)}; expected positive seconds or :none"
        )
    end
  end

  defp incr_ttl(nil), do: :none
  defp incr_ttl(secs), do: secs

  # -- storage: increment and reset (spec 13.4, 13.7) --------------------------

  @doc """
  Atomically increment a tag's version (spec 13.4) and return the new version.

  Options: `ttl: seconds | :none` overrides the policy TTL for this write.
  A constant tag is a no-op returning its version.
  """
  @spec increment(struct(), keyword()) :: integer()
  def increment(tag, opts \\ [])
  def increment(%Constant{} = t, _opts), do: version(t)

  def increment(%Standard{} = t, opts) do
    d = describe(t)
    validate!(d)
    handler = handler_for(t)
    vkey = version_key(d)
    ttl = effective_ttl(d.name, Keyword.get(opts, :ttl))
    CacheHandler.set_nx(handler, vkey, Integer.to_string(seed_now()), ttl)
    do_incr(handler, vkey, ttl, true)
  end

  defp do_incr(handler, vkey, ttl, retry?) do
    {:ok, v} = parse_version(CacheHandler.incr(handler, vkey, incr_ttl(ttl)))
    v
  rescue
    e in Error ->
      if e.code == :not_integer do
        case parse_version(CacheHandler.get(handler, vkey)) do
          {:ok, _} ->
            Error.raise!(:overflow, "version at #{inspect(vkey)} is at the int64 maximum")

          :error when retry? ->
            legacy_overwrite(handler, vkey, ttl)
            do_incr(handler, vkey, ttl, false)

          :error ->
            reraise e, __STACKTRACE__
        end
      else
        reraise e, __STACKTRACE__
      end
  end

  @doc """
  Reset a tag's version to a fresh seed, never lowering it (spec 13.7). Returns the
  new version. Options: `ttl: seconds | :none`.
  """
  @spec reset(struct(), keyword()) :: integer()
  def reset(tag, opts \\ [])
  def reset(%Constant{} = t, _opts), do: version(t)

  def reset(%Standard{} = t, opts) do
    d = describe(t)
    validate!(d)
    handler = handler_for(t)
    vkey = version_key(d)
    ttl = effective_ttl(d.name, Keyword.get(opts, :ttl))
    current = read_version(handler, d)
    s = seed_now()

    if s > current do
      CacheHandler.set(handler, vkey, Integer.to_string(s), ttl)
      s
    else
      do_incr(handler, vkey, ttl, true)
    end
  end
end
