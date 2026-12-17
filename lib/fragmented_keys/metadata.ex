defmodule FragmentedKeys.Metadata do
  @moduledoc """
  FK/2 metadata sidecar (FK-SPEC 16).

  A cached value stored under digest `D` gets a sidecar at `D ":meta"`: one compact
  JSON object `{"stored_at":..,"origin_request_id":..,"ttl_s":..}` with the same TTL,
  written together with the value in one `set_multi`. Reads fetch the value and the
  sidecar in one `get_multi`.

  Reading sidecars needs the `JSON` module (Elixir 1.18+ on OTP 27+), which is why
  no JSON dependency is added.
  """

  alias FragmentedKeys.{CacheHandler, Configuration, Key}

  @type meta :: %{stored_at: String.t(), origin_request_id: String.t(), ttl_s: integer() | nil}

  @doc """
  Resolve `key`, then write `value` and its sidecar to `handler` in one round trip.
  Returns the digest.

  Options: `:origin_request_id` (required), `:ttl` (seconds; default none).
  """
  @spec put(Key.t(), struct(), String.t(), keyword()) :: String.t()
  def put(%Key{} = key, handler, value, opts) do
    origin = Keyword.fetch!(opts, :origin_request_id)
    ttl = Keyword.get(opts, :ttl)
    digest = Key.get_key_str(key)
    meta = encode_sidecar(Configuration.now_ms(), origin, ttl)

    :ok =
      CacheHandler.set_multi(CacheHandler.strict(handler), [
        {digest, value, ttl},
        {digest <> ":meta", meta, ttl}
      ])

    digest
  end

  @doc """
  Read values and sidecars for `keys` with exactly one `get_multi` (spec 16.4).

  Returns one `%{value: binary | nil, meta: meta | nil}` per key. An absent or
  invalid sidecar yields `meta: nil`; a sidecar without a value is ignored (16.5).
  """
  @spec get(struct(), [Key.t()]) :: [%{value: String.t() | nil, meta: meta() | nil}]
  def get(handler, keys) do
    digests = Enum.map(keys, &Key.get_key_str/1)
    wanted = Enum.flat_map(digests, &[&1, &1 <> ":meta"])
    got = CacheHandler.get_multi(CacheHandler.strict(handler), wanted)

    Enum.map(digests, fn d ->
      case Map.fetch(got, d) do
        {:ok, value} -> %{value: value, meta: decode_sidecar(Map.get(got, d <> ":meta"))}
        :error -> %{value: nil, meta: nil}
      end
    end)
  end

  @doc "Compact sidecar JSON with the member order and escaping of spec 16.2."
  def encode_sidecar(now_ms, origin_request_id, ttl) do
    stored_at =
      now_ms |> Integer.floor_div(1000) |> DateTime.from_unix!() |> DateTime.to_iso8601()

    ttl_json = if is_integer(ttl), do: Integer.to_string(ttl), else: "null"

    ~s({"stored_at":) <>
      json_string(stored_at) <>
      ~s(,"origin_request_id":) <>
      json_string(origin_request_id) <> ~s(,"ttl_s":) <> ttl_json <> "}"
  end

  defp json_string(s), do: ~s(") <> escape(s, "") <> ~s(")

  defp escape(<<>>, acc), do: acc
  defp escape(<<?", rest::binary>>, acc), do: escape(rest, acc <> ~S(\"))
  defp escape(<<?\\, rest::binary>>, acc), do: escape(rest, acc <> ~S(\\))

  defp escape(<<c, rest::binary>>, acc) when c < 0x20 do
    hex = c |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(2, "0")
    escape(rest, acc <> "\\u00" <> hex)
  end

  defp escape(<<c, rest::binary>>, acc), do: escape(rest, acc <> <<c>>)

  @doc false
  def decode_sidecar(nil), do: nil

  def decode_sidecar(raw) when is_binary(raw) do
    case JSON.decode(raw) do
      {:ok, %{"stored_at" => at, "origin_request_id" => o, "ttl_s" => ttl}}
      when is_binary(at) and is_binary(o) and (is_nil(ttl) or is_integer(ttl)) ->
        %{stored_at: at, origin_request_id: o, ttl_s: ttl}

      _ ->
        nil
    end
  end
end
