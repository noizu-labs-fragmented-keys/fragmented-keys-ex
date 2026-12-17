defmodule FragmentedKeys.Tag.Standard do
  @moduledoc """
  A tag whose version is stored in cache and can be incremented.

  Incrementing the version causes all composite keys that include this
  tag-instance to resolve to a new cache key, effectively invalidating
  the old cached values without deleting them.
  """

  defstruct [:tag, :instance, :version, :handler, :prefix, :profile]

  @type t :: %__MODULE__{
          tag: String.t(),
          instance: String.t(),
          version: float() | nil,
          handler: struct() | nil,
          prefix: String.t(),
          profile: :fk1 | :fk2 | nil
        }

  @doc """
  Create a new standard tag.

  ## Options

    * `:version` — initial version (default: fetched from cache on first access)
    * `:handler` — cache handler override (default: global default)
    * `:prefix` — tag name prefix (default: process prefix of the profile, resolved now)
    * `:profile` — `:fk1` or `:fk2` (default: `Configuration.get_profile/0`)

  Under FK/2 a pinned `:version` must be an integer and bypasses storage.
  """
  def new(tag, instance \\ "", opts \\ []) do
    profile = opts[:profile] || FragmentedKeys.Configuration.get_profile()

    if profile == :fk2, do: FragmentedKeys.FK2.validate_name!(tag)

    %__MODULE__{
      tag: tag,
      instance: to_string(instance),
      version: opts[:version],
      handler: opts[:handler],
      prefix: opts[:prefix] || FragmentedKeys.Configuration.get_prefix(profile),
      profile: profile
    }
  end
end
