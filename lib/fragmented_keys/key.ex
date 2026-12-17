defmodule FragmentedKeys.Key do
  @moduledoc """
  A composite cache key built from multiple versioned tags.

  The final key string is an MD5 hash of the base key name combined
  with each tag's name and current version, so that any tag version
  change produces a completely different key.
  """

  alias FragmentedKeys.{CacheHandler, Configuration, FK2, Tag}

  defstruct [:key, :group_id, :profile, :epoch_prefix, tags: []]

  @type t :: %__MODULE__{
          key: String.t(),
          group_id: String.t(),
          profile: :fk1 | :fk2 | nil,
          epoch_prefix: String.t() | nil,
          tags: [struct()]
        }

  @doc """
  Create a new composite key from a name and list of tags.

  ## Options

    * `:group_id` — group id (default `""`)
    * `:profile` — `:fk1` or `:fk2` (default: `Configuration.get_profile/0`)
    * `:epoch_prefix` — FK/2 only: prefix of the implicit epoch tag (a key ring's
      default prefix); `nil` means the process prefix, read at resolution time
  """
  def new(key, tags \\ [], opts \\ []) do
    %__MODULE__{
      key: key,
      tags: tags,
      group_id: opts[:group_id] || "",
      profile: opts[:profile] || Configuration.get_profile(),
      epoch_prefix: opts[:epoch_prefix]
    }
  end

  @doc "Append a tag to this key's composition. Returns updated key."
  def add_tag(%__MODULE__{tags: tags} = k, tag) do
    %{k | tags: tags ++ [tag]}
  end

  @doc """
  Build the composite key string.

  When `hash` is `true` (default) the key is returned as an MD5
  hex digest suitable for use as a cache key. Pass `false` to
  get the raw string for debugging.
  """
  def get_key_str(key, hash \\ true)

  def get_key_str(%__MODULE__{profile: :fk2} = key, hash) do
    raw = FK2.composite(key.key, key.group_id, resolve_tags(key))
    if hash, do: FK2.digest(raw), else: raw
  end

  def get_key_str(%__MODULE__{} = key, hash) do
    tags = gather_group_versions(key.tags)

    tag_parts =
      Enum.map(tags, fn tag ->
        ":t#{Tag.get_tag_name(tag)}:v#{Tag.get_tag_version(tag)}"
      end)

    raw = "#{key.key}_#{key.group_id}" <> Enum.join(tag_parts)

    if hash do
      :crypto.hash(:md5, raw) |> Base.encode16(case: :lower)
    else
      raw
    end
  end

  @doc """
  FK/2: the resolved tags of the key in canonical order (including the implicit
  epoch tag), each `%{kind, name, instance, prefix, version}`. Raises
  `FragmentedKeys.Error` on failure.
  """
  def resolve_tags(%__MODULE__{profile: :fk2} = key) do
    FK2.resolve(key.tags, key.epoch_prefix)
  end

  @doc "FK/2: vtags of the key, `name:instance@vVERSION`, in canonical order (spec 10.1)."
  def vtags(%__MODULE__{} = key), do: key |> resolve_tags() |> FK2.vtags() |> elem(0)

  @doc "FK/2: surrogate keys of the key, `name:instance`, in canonical order (spec 10.2)."
  def surrogate_keys(%__MODULE__{} = key), do: key |> resolve_tags() |> FK2.vtags() |> elem(1)

  # -- bulk version fetching -------------------------------------------------

  defp gather_group_versions(tags) do
    # Group delegatable tags by handler group name
    {grouped, handler_map} =
      Enum.reduce(tags, {%{}, %{}}, fn tag, {groups, handlers} ->
        handler = Tag.get_cache_handler(tag)
        group = CacheHandler.group_name(handler)

        if Tag.delegate_cache_query(tag, group) do
          groups = Map.update(groups, group, [tag], &(&1 ++ [tag]))
          handlers = Map.put_new(handlers, group, handler)
          {groups, handlers}
        else
          {groups, handlers}
        end
      end)

    # Bulk fetch versions for each handler group
    version_map =
      Enum.reduce(grouped, %{}, fn {group, group_tags}, acc ->
        handler = Map.fetch!(handler_map, group)
        keys = Enum.map(group_tags, &Tag.get_tag_name/1)
        results = CacheHandler.get_multi(handler, keys)
        Map.merge(acc, results)
      end)

    # Apply fetched versions to tag copies
    Enum.map(tags, fn tag ->
      name = Tag.get_tag_name(tag)

      case Map.get(version_map, name) do
        nil -> tag
        raw -> %{tag | version: Tag.parse_version(raw)}
      end
    end)
  end
end
