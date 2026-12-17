defmodule FragmentedKeys.Tag.Constant do
  @moduledoc """
  A tag with a fixed version that never changes.

  Useful for incorporating non-versionable data into composite keys.
  Increment, reset, and set operations are no-ops.
  """

  defstruct [:tag, :instance, :version, :handler, :prefix, :profile]

  @type t :: %__MODULE__{
          tag: String.t(),
          instance: String.t(),
          version: float() | integer() | String.t(),
          handler: struct() | nil,
          prefix: String.t(),
          profile: :fk1 | :fk2 | nil
        }

  @doc """
  Create a new constant tag.

  ## Options

    * `:version` — fixed version (default: `1.0` under FK/1, `1` under FK/2)
    * `:handler` — cache handler override (default: global default)
    * `:prefix` — tag name prefix (default: process prefix of the profile, resolved now)
    * `:profile` — `:fk1` or `:fk2` (default: `Configuration.get_profile/0`)
  """
  def new(tag, instance \\ "", opts \\ []) do
    profile = opts[:profile] || FragmentedKeys.Configuration.get_profile()
    default_version = if profile == :fk2, do: 1, else: 1.0

    if profile == :fk2, do: FragmentedKeys.FK2.validate_name!(tag)

    %__MODULE__{
      tag: tag,
      instance: to_string(instance),
      version: opts[:version] || default_version,
      handler: opts[:handler],
      prefix: opts[:prefix] || FragmentedKeys.Configuration.get_prefix(profile),
      profile: profile
    }
  end
end
