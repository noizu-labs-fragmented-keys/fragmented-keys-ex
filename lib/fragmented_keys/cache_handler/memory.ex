defmodule FragmentedKeys.CacheHandler.Memory do
  @moduledoc """
  In-memory cache handler backed by an Agent. For testing and temporary caching.

  Each `new/0` call creates an independent cache instance.

  ## Atomicity (FK-SPEC 15.4)

  Every operation, including the compound `incr/3` and `set_nx/4`, runs as a
  single message inside the Agent process, so operations are serialised and
  atomic. A GenServer-owned map was chosen over ETS `update_counter` because the
  stored values are strings with optional TTLs: counter ops cannot detect
  `not_integer`, apply the TTL in the same step or express set-if-absent
  with expiry.

  ## Clock

  TTL expiry reads `FragmentedKeys.Configuration.now_ms/0` (the injectable
  process clock) unless the handler was created with `clock: fun` (a 0-arity
  function returning Unix ms) or `set_clock/2` is used.

  ## Options for `new/1`

    * `:clock` - handler-local clock function
    * `:group_name` - handler group name (default `"MemoryHandler"`)
    * any other option is passed to `Agent.start_link/2`
  """

  defstruct [:pid, group: "MemoryHandler"]

  @type t :: %__MODULE__{pid: pid(), group: String.t()}

  @doc "Create a new independent in-memory cache instance."
  def new(opts \\ []) do
    {clock, opts} = Keyword.pop(opts, :clock)
    {group, opts} = Keyword.pop(opts, :group_name, "MemoryHandler")
    {:ok, pid} = Agent.start_link(fn -> %{data: %{}, clock: clock} end, opts)
    %__MODULE__{pid: pid, group: group}
  end

  @doc "Clear all cached values."
  def clear(%__MODULE__{pid: pid}) do
    Agent.update(pid, &%{&1 | data: %{}})
  end

  @doc "Stop the underlying Agent process."
  def stop(%__MODULE__{pid: pid}) do
    Agent.stop(pid)
  end

  @doc "Set a handler-local clock: a 0-arity function, an integer (fixed Unix ms) or `nil` (use the process clock)."
  def set_clock(%__MODULE__{pid: pid}, clock) do
    clock = if is_integer(clock), do: fn -> clock end, else: clock
    Agent.update(pid, &%{&1 | clock: clock})
  end

  @doc "Remaining TTL of a key in milliseconds, or `nil` if absent or without TTL."
  def ttl_ms(%__MODULE__{pid: pid}, key) do
    Agent.get(pid, fn st ->
      now = now(st)

      case live(st, key, now) do
        {_v, exp} when is_integer(exp) -> exp - now
        _ -> nil
      end
    end)
  end

  @doc false
  def op(%__MODULE__{pid: pid}, fun),
    do: Agent.get_and_update(pid, fn st -> fun.(st, now(st)) end)

  @doc false
  def now(%{clock: nil}), do: FragmentedKeys.Configuration.now_ms()
  def now(%{clock: fun}), do: fun.()

  @doc false
  def live(%{data: data}, key, now) do
    case data do
      %{^key => {_v, exp} = entry} when is_nil(exp) or exp > now -> entry
      _ -> nil
    end
  end

  @doc false
  def exp_for(nil, _now), do: nil
  def exp_for(ttl, now), do: now + ttl * 1000

  @doc false
  def put(st, key, value, exp), do: %{st | data: Map.put(st.data, key, {value, exp})}
end

defimpl FragmentedKeys.CacheHandler, for: FragmentedKeys.CacheHandler.Memory do
  alias FragmentedKeys.{Error, FK2}
  alias FragmentedKeys.CacheHandler.Memory

  def group_name(%{group: group}), do: group

  def strict(handler), do: handler

  def get(handler, key) do
    Memory.op(handler, fn st, now ->
      case Memory.live(st, key, now) do
        {v, _} -> {v, st}
        nil -> {nil, st}
      end
    end)
  end

  def set(handler, key, value, ttl) do
    Memory.op(handler, fn st, now ->
      {:ok, Memory.put(st, key, value, Memory.exp_for(ttl, now))}
    end)
  end

  def get_multi(handler, keys) do
    Memory.op(handler, fn st, now ->
      found =
        for k <- keys, {v, _} <- [Memory.live(st, k, now)], into: %{}, do: {k, v}

      {found, st}
    end)
  end

  def set_nx(handler, key, value, ttl) do
    Memory.op(handler, fn st, now ->
      case Memory.live(st, key, now) do
        nil -> {true, Memory.put(st, key, value, Memory.exp_for(ttl, now))}
        _ -> {false, st}
      end
    end)
  end

  def incr(handler, key, ttl) do
    result =
      Memory.op(handler, fn st, now ->
        entry = Memory.live(st, key, now)

        current =
          case entry do
            nil -> {:ok, 0}
            {v, _} -> FK2.parse_version(v)
          end

        case current do
          {:ok, n} when n < 9_223_372_036_854_775_807 ->
            exp =
              case {ttl, entry} do
                {:keep, nil} -> nil
                {:keep, {_, e}} -> e
                {:none, _} -> nil
                {secs, _} -> Memory.exp_for(secs, now)
              end

            new = Integer.to_string(n + 1)
            {{:ok, new}, Memory.put(st, key, new, exp)}

          _ ->
            {:not_integer, st}
        end
      end)

    case result do
      {:ok, new} ->
        new

      :not_integer ->
        raise Error,
          code: :not_integer,
          message: "value at #{inspect(key)} is not an int64 or would overflow"
    end
  end

  def set_multi(handler, entries) do
    Memory.op(handler, fn st, now ->
      st =
        Enum.reduce(entries, st, fn {k, v, ttl}, acc ->
          Memory.put(acc, k, v, Memory.exp_for(ttl, now))
        end)

      {:ok, st}
    end)
  end
end
