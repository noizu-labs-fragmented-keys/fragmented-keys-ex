defmodule FragmentedKeys.CacheHandler.Redis do
  @moduledoc """
  Redis cache handler using Redix.

  Requires the `:redix` dependency.

  The FK/1 operations (`get/2`, `set/4`, `get_multi/2`) keep their historical
  fail-soft behaviour (errors become misses). FK/2 resolves through `strict/1`,
  which raises `FragmentedKeys.Error` (`:backend_unavailable`) instead.

  ## Atomic operations (FK-SPEC 13.1, 15)

    * `set_nx/4` is one `SET key value NX [PX ms]`.
    * `incr/3` is a single Lua `EVAL`: `INCR`, then `PEXPIRE` / `PERSIST` only if
      the `INCR` succeeded, then returns the stored value via `GET`. A Lua script
      was chosen over `MULTI`/`EXEC` because a transaction cannot make the TTL step
      conditional on `INCR` succeeding (it would persist/expire a non-integer
      value). Lua numbers are doubles, so the result is read back as a string
      (`GET`) rather than returned as the `INCR` integer reply, avoiding precision
      loss above 2^53.
    * `set_multi/2` is a `MULTI`/`EXEC` transaction of `SET` commands.
  """

  defstruct [:conn, strict: false]

  @type t :: %__MODULE__{conn: pid() | atom(), strict: boolean()}

  @incr_script """
  local r = redis.pcall('INCR', KEYS[1])
  if type(r) == 'table' and r.err then return r end
  if ARGV[1] == 'none' then
    redis.call('PERSIST', KEYS[1])
  elseif ARGV[1] ~= 'keep' then
    redis.call('PEXPIRE', KEYS[1], ARGV[1])
  end
  return redis.call('GET', KEYS[1])
  """

  @doc "Wrap a Redix connection pid or registered name as a cache handler."
  def new(conn), do: %__MODULE__{conn: conn}

  @doc "Remaining TTL in milliseconds (`PTTL`), or `nil` if the key is absent or has none."
  def ttl_ms(%__MODULE__{conn: conn}, key) do
    case Redix.command(conn, ["PTTL", key]) do
      {:ok, n} when is_integer(n) and n >= 0 -> n
      _ -> nil
    end
  end

  @doc false
  def incr_script, do: @incr_script
end

defimpl FragmentedKeys.CacheHandler, for: FragmentedKeys.CacheHandler.Redis do
  alias FragmentedKeys.Error

  def group_name(_handler), do: "RedisHandler"

  def strict(handler), do: %{handler | strict: true}

  def get(%{conn: conn, strict: strict}, key) do
    case Redix.command(conn, ["GET", key]) do
      {:ok, val} -> val
      {:error, e} -> fail(strict, e, nil)
    end
  end

  def set(%{conn: conn, strict: strict}, key, value, nil) do
    case Redix.command(conn, ["SET", key, value]) do
      {:ok, _} -> :ok
      {:error, e} -> fail(strict, e, :ok)
    end
  end

  def set(%{conn: conn, strict: strict}, key, value, ttl) do
    case Redix.command(conn, ["SETEX", key, to_string(ttl), value]) do
      {:ok, _} -> :ok
      {:error, e} -> fail(strict, e, :ok)
    end
  end

  def get_multi(_handler, []), do: %{}

  def get_multi(%{conn: conn, strict: strict}, keys) do
    case Redix.command(conn, ["MGET" | keys]) do
      {:ok, values} ->
        keys
        |> Enum.zip(values)
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> Map.new()

      {:error, e} ->
        fail(strict, e, %{})
    end
  end

  def set_nx(%{conn: conn}, key, value, ttl) do
    cmd = ["SET", key, value, "NX"] ++ px(ttl)

    case Redix.command(conn, cmd) do
      {:ok, "OK"} -> true
      {:ok, nil} -> false
      {:error, e} -> fail(true, e, nil)
    end
  end

  def incr(%{conn: conn}, key, ttl) do
    arg =
      case ttl do
        :keep -> "keep"
        :none -> "none"
        secs -> Integer.to_string(secs * 1000)
      end

    case Redix.command(conn, [
           "EVAL",
           FragmentedKeys.CacheHandler.Redis.incr_script(),
           "1",
           key,
           arg
         ]) do
      {:ok, value} when is_binary(value) ->
        value

      {:error, %{message: msg} = e} when is_binary(msg) ->
        if String.contains?(msg, "not an integer or out of range") or
             String.contains?(msg, "would overflow") do
          raise Error,
            code: :not_integer,
            message: "value at #{inspect(key)} is not an int64 or would overflow"
        else
          fail(true, e, nil)
        end

      {:error, e} ->
        fail(true, e, nil)
    end
  end

  def set_multi(_handler, []), do: :ok

  def set_multi(%{conn: conn}, entries) do
    cmds =
      for {k, v, ttl} <- entries do
        ["SET", k, v] ++ px(ttl)
      end

    case Redix.transaction_pipeline(conn, cmds) do
      {:ok, _} -> :ok
      {:error, e} -> fail(true, e, :ok)
    end
  end

  defp px(nil), do: []
  defp px(ttl), do: ["PX", Integer.to_string(ttl * 1000)]

  defp fail(true, e, _soft) do
    raise Error, code: :backend_unavailable, message: "redis: " <> Exception.message(e)
  end

  defp fail(false, _e, soft), do: soft
end
