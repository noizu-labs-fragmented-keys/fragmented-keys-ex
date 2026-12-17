defmodule FragmentedKeys.Shim.Store do
  @moduledoc """
  Conformance-shim wrapper around a real handler: adds fault injection and call
  counters (PROTOCOL.md `store.fault`, `store.stats`). Test tooling only; it is
  not part of the library API.
  """

  defstruct [:name, :inner, :ctl]

  @ops [:get, :set, :set_nx, :incr, :get_multi, :set_multi]

  def new(name, inner) do
    {:ok, ctl} = Agent.start_link(fn -> %{down: false, stats: zero()} end)
    %__MODULE__{name: name, inner: inner, ctl: ctl}
  end

  defp zero, do: Map.new(@ops, &{&1, 0})

  def stop(%__MODULE__{ctl: ctl}), do: Agent.stop(ctl)

  def set_down(%__MODULE__{ctl: ctl}, down), do: Agent.update(ctl, &%{&1 | down: down})

  def stats(%__MODULE__{ctl: ctl}),
    do: Agent.get(ctl, & &1.stats) |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)

  def reset_stats(%__MODULE__{ctl: ctl}), do: Agent.update(ctl, &%{&1 | stats: zero()})

  @doc false
  def call(%__MODULE__{ctl: ctl}, op, fun) do
    down =
      Agent.get_and_update(ctl, fn st -> {st.down, put_in(st.stats[op], st.stats[op] + 1)} end)

    if down do
      FragmentedKeys.Error.raise!(:backend_unavailable, "handler is down (fault injection)")
    end

    fun.()
  end
end

defimpl FragmentedKeys.CacheHandler, for: FragmentedKeys.Shim.Store do
  alias FragmentedKeys.CacheHandler, as: H
  alias FragmentedKeys.Shim.Store

  def group_name(s), do: s.name
  def strict(s), do: %{s | inner: H.strict(s.inner)}
  def get(s, k), do: Store.call(s, :get, fn -> H.get(s.inner, k) end)
  def set(s, k, v, ttl), do: Store.call(s, :set, fn -> H.set(s.inner, k, v, ttl) end)
  def get_multi(s, ks), do: Store.call(s, :get_multi, fn -> H.get_multi(s.inner, ks) end)
  def set_nx(s, k, v, ttl), do: Store.call(s, :set_nx, fn -> H.set_nx(s.inner, k, v, ttl) end)
  def incr(s, k, ttl), do: Store.call(s, :incr, fn -> H.incr(s.inner, k, ttl) end)
  def set_multi(s, es), do: Store.call(s, :set_multi, fn -> H.set_multi(s.inner, es) end)
end
