defmodule FragmentedKeys.Configuration do
  @moduledoc """
  Global configuration for the fragmented keys library.

  Uses `:persistent_term` for storage, so no supervision tree is required.

  ## Profiles

  `FK/1` (the default) is the legacy behaviour. `FK/2` implements FK-SPEC 2.0.
  Select it process-wide with `set_profile(:fk2)`, or per key / key ring / tag
  with the `:profile` option (`Key.new/3`, `KeyRing.new/1`, `Standard.new/3`).

  ## FK/2 settings

    * `set_epoch/1` - process epoch (default `1`), read at key resolution time
    * `set_version_ttl_default/1` - seconds or `:none` (default 21 days)
    * `set_version_ttl_kinds/1` - per-kind TTL table `%{"tag name" => seconds | :none}`
    * `set_clock/1` - injectable wall clock (a 0-arity function returning Unix ms)
  """

  @prefix_key {__MODULE__, :global_prefix}
  @handler_key {__MODULE__, :default_cache_handler}
  @profile_key {__MODULE__, :profile}
  @epoch_key {__MODULE__, :epoch}
  @ttl_default_key {__MODULE__, :version_ttl_default}
  @ttl_kinds_key {__MODULE__, :version_ttl_kinds}
  @clock_key {__MODULE__, :clock}

  @all_keys [
    @prefix_key,
    @handler_key,
    @profile_key,
    @epoch_key,
    @ttl_default_key,
    @ttl_kinds_key,
    @clock_key
  ]

  @default_version_ttl 1_814_400

  @doc "Set the default cache handler used by tags that don't specify one."
  def set_default_cache_handler(handler) do
    :persistent_term.put(@handler_key, handler)
  end

  @doc "Return the default cache handler. Raises if none has been configured."
  def get_default_cache_handler do
    case :persistent_term.get(@handler_key, nil) do
      nil ->
        raise RuntimeError,
              "No default cache handler configured. " <>
                "Call Configuration.set_default_cache_handler/1 first."

      handler ->
        handler
    end
  end

  @doc "Set the global prefix used in tag name generation (both profiles)."
  def set_global_prefix(prefix) when is_binary(prefix) do
    :persistent_term.put(@prefix_key, prefix)
  end

  @doc "Return the FK/1 global prefix. Defaults to `\"DefaultPrefix\"`."
  def get_global_prefix do
    :persistent_term.get(@prefix_key, "DefaultPrefix")
  end

  @doc "Return the process default prefix for a profile (FK/2 defaults to the empty string)."
  def get_prefix(:fk1), do: get_global_prefix()
  def get_prefix(:fk2), do: :persistent_term.get(@prefix_key, "")
  def get_prefix(nil), do: get_global_prefix()

  @doc "Select the process-wide default profile, `:fk1` (default) or `:fk2`."
  def set_profile(profile) when profile in [:fk1, :fk2] do
    :persistent_term.put(@profile_key, profile)
  end

  @doc "Return the process-wide default profile."
  def get_profile, do: :persistent_term.get(@profile_key, :fk1)

  @doc "Set the process epoch (FK/2, spec 12.2). Default `1`."
  def set_epoch(epoch) when is_integer(epoch), do: :persistent_term.put(@epoch_key, epoch)

  @doc "Return the process epoch."
  def get_epoch, do: :persistent_term.get(@epoch_key, 1)

  @doc "Set the default version TTL in seconds, or `:none` (spec 13.8)."
  def set_version_ttl_default(ttl) when ttl == :none or (is_integer(ttl) and ttl > 0) do
    :persistent_term.put(@ttl_default_key, ttl)
  end

  @doc "Return the default version TTL (default 21 days)."
  def get_version_ttl_default,
    do: :persistent_term.get(@ttl_default_key, @default_version_ttl)

  @doc """
  Replace the per-kind TTL table. A kind is a raw tag name; values are seconds or
  `:none`. The table is a plain in-process map: hard-code it if you like.
  """
  def set_version_ttl_kinds(%{} = table), do: :persistent_term.put(@ttl_kinds_key, table)

  @doc "Return the per-kind TTL table."
  def get_version_ttl_kinds, do: :persistent_term.get(@ttl_kinds_key, %{})

  @doc "Effective policy TTL for a tag name: per-kind entry, else the default."
  def version_ttl(kind) do
    case get_version_ttl_kinds() do
      %{^kind => ttl} -> ttl
      _ -> get_version_ttl_default()
    end
  end

  @doc "Inject a wall clock: a 0-arity function returning Unix milliseconds, or `nil` for the system clock."
  def set_clock(nil) do
    :persistent_term.erase(@clock_key)
    :ok
  end

  def set_clock(fun) when is_function(fun, 0), do: :persistent_term.put(@clock_key, fun)

  @doc "Current wall clock time in whole Unix milliseconds."
  def now_ms do
    case :persistent_term.get(@clock_key, nil) do
      nil -> System.system_time(:millisecond)
      fun -> fun.()
    end
  end

  @doc "Reset configuration to defaults. Useful for testing."
  def reset do
    Enum.each(@all_keys, &:persistent_term.erase/1)
  end
end
