defprotocol FragmentedKeys.CacheHandler do
  @moduledoc """
  Protocol for cache backend implementations.

  `group_name/1`, `get/2`, `set/4` and `get_multi/2` are the FK/1 contract.
  The FK/2 profile (FK-SPEC 2.0, 13.1) additionally uses `strict/1`,
  `set_nx/4`, `incr/3` and `set_multi/2`.
  """

  @doc "Return a unique identifier for this handler type."
  @spec group_name(t) :: String.t()
  def group_name(handler)

  @doc "Fetch a single value by key. Returns nil on miss."
  @spec get(t, String.t()) :: String.t() | nil
  def get(handler, key)

  @doc "Store a value, optionally with a TTL in seconds (`nil` = no expiry, replaces any TTL)."
  @spec set(t, String.t(), String.t(), non_neg_integer() | nil) :: :ok
  def set(handler, key, value, ttl)

  @doc "Fetch multiple values at once. Returns map of found key-value pairs."
  @spec get_multi(t, [String.t()]) :: %{String.t() => String.t()}
  def get_multi(handler, keys)

  @doc """
  Return a handler whose `get/2`, `set/4` and `get_multi/2` raise
  `FragmentedKeys.Error` (`:backend_unavailable`) instead of swallowing
  failures. FK/2 always resolves through the strict form (spec 14.1).
  """
  @spec strict(t) :: t
  def strict(handler)

  @doc "Write only if the key does not exist. Returns whether it wrote. Atomic."
  @spec set_nx(t, String.t(), String.t(), non_neg_integer() | nil) :: boolean()
  def set_nx(handler, key, value, ttl)

  @doc """
  Atomically add 1 to the base-10 int64 at `key` (missing = 0) and return the new
  value as a string. Raises `FragmentedKeys.Error` with `:not_integer` for a value
  that is not a canonical int64 or on overflow. `ttl` is `:keep` (leave unchanged),
  `:none` (remove) or seconds, applied in the same atomic step.
  """
  @spec incr(t, String.t(), :keep | :none | pos_integer()) :: String.t()
  def incr(handler, key, ttl)

  @doc "Write `[{key, value, ttl}]` entries in one round trip."
  @spec set_multi(t, [{String.t(), String.t(), non_neg_integer() | nil}]) :: :ok
  def set_multi(handler, entries)
end
