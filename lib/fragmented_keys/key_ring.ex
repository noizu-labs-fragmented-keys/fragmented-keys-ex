defmodule FragmentedKeys.KeyRing do
  @moduledoc """
  Factory for creating and managing related keys with predefined configurations.

  Define key templates once with `define_key/3`, then retrieve configured
  `Key` objects with `get_key_obj/3` or via `key_obj/3`.
  """

  alias FragmentedKeys.{CacheHandler, Configuration, Error, Key}
  alias FragmentedKeys.Tag.{Standard, Constant}

  defstruct [
    :default_handler_name,
    :default_prefix,
    :profile,
    global_options: %{},
    global_tag_options: %{},
    cache_handlers: %{},
    key_definitions: %{}
  ]

  @type t :: %__MODULE__{}

  @doc """
  Create a new KeyRing.

  ## Options

    * `:cache_handlers` — map of name to handler struct (default: `%{"memory" => Memory.new()}`)
    * `:default_cache_handler` — name of the default handler (default: `"memory"`)
    * `:default_prefix` — prefix for tag names (default: `"DefaultPrefix"`)
    * `:global_options` — options merged into every tag (default: `%{}`)
    * `:global_tag_options` — per-tag-name option overrides (default: `%{}`)
    * `:profile` — `:fk1` or `:fk2` (default: `Configuration.get_profile/0`)

  Under FK/2 there is no built-in memory handler or prefix: an unset
  `:default_cache_handler` falls back to the process default handler and an unset
  `:default_prefix` to the process prefix (spec 11.4).
  """
  def new(opts \\ []) do
    profile = opts[:profile] || Configuration.get_profile()
    fk2? = profile == :fk2

    default_handler_name =
      Keyword.get(opts, :default_cache_handler, if(fk2?, do: nil, else: "memory"))

    default_prefix = Keyword.get(opts, :default_prefix, if(fk2?, do: nil, else: "DefaultPrefix"))

    cache_handlers =
      Keyword.get_lazy(opts, :cache_handlers, fn ->
        if fk2?, do: %{}, else: %{"memory" => CacheHandler.Memory.new()}
      end)

    %__MODULE__{
      profile: profile,
      global_options: Keyword.get(opts, :global_options, %{}),
      global_tag_options: Keyword.get(opts, :global_tag_options, %{}),
      default_handler_name: default_handler_name,
      default_prefix: default_prefix,
      cache_handlers: cache_handlers,
      key_definitions: %{}
    }
  end

  # -- handler resolution ----------------------------------------------------

  defp resolve_handler(%__MODULE__{profile: :fk2, default_handler_name: nil}, nil), do: nil

  defp resolve_handler(%__MODULE__{} = ring, nil) do
    resolve_handler(ring, ring.default_handler_name)
  end

  defp resolve_handler(%__MODULE__{cache_handlers: handlers} = ring, name) do
    case Map.get(handlers, name) do
      nil when ring.profile == :fk2 ->
        Error.raise!(:unknown_ref, "unknown cache handler: #{inspect(name)}")

      nil ->
        raise ArgumentError, "Unknown cache handler: #{inspect(name)}"

      handler ->
        handler
    end
  end

  # -- tag options -----------------------------------------------------------

  @doc "Set option overrides for a specific tag name."
  def set_tag_options(%__MODULE__{} = ring, tag, options) do
    %{ring | global_tag_options: Map.put(ring.global_tag_options, tag, options)}
  end

  @doc "Return merged options for a tag: global -> per-tag -> extra."
  def get_tag_options(%__MODULE__{} = ring, tag, extra \\ %{}) do
    ring.global_options
    |> Map.merge(Map.get(ring.global_tag_options, tag, %{}))
    |> Map.merge(extra)
  end

  @doc "Replace the global options applied to all tags."
  def set_global_options(%__MODULE__{} = ring, options) do
    %{ring | global_options: options}
  end

  @doc "Return the current global options map."
  def get_global_options(%__MODULE__{} = ring), do: ring.global_options

  # -- tag factory -----------------------------------------------------------

  @doc "Create a tag instance with merged options from the ring's configuration."
  def tag(%__MODULE__{} = ring, tag_name, instance, options \\ %{}) do
    opts = get_tag_options(ring, tag_name, options)
    handler = resolve_handler(ring, opts["cache_handler"])
    prefix = opts["prefix"] || ring.default_prefix
    tag_type = opts["type"] || "standard"
    version = opts["version"]

    case tag_type do
      "constant" ->
        Constant.new(tag_name, instance,
          version: if(ring.profile == :fk2, do: version, else: version || 1.0),
          handler: handler,
          prefix: prefix,
          profile: ring.profile
        )

      _ ->
        Standard.new(tag_name, instance,
          version: version,
          handler: handler,
          prefix: prefix,
          profile: ring.profile
        )
    end
  end

  # -- key definitions -------------------------------------------------------

  @doc """
  Define a reusable key template. Returns updated ring.

  `params` is a list where each element is either a tag name string
  or a map with at least a `"tag"` key and optional overrides
  (`"cache_handler"`, `"type"`, `"version"`, `"prefix"`).
  """
  def define_key(%__MODULE__{} = ring, key, params, globals \\ %{}) do
    if ring.profile == :fk2, do: validate_params!(params)

    %{
      ring
      | key_definitions: Map.put(ring.key_definitions, key, %{params: params, globals: globals})
    }
  end

  # FK/2 (spec 11.2): tag names must be unique within a ring template.
  defp validate_params!(params) do
    names = Enum.map(params, &param_name/1)

    Enum.each(names, fn n ->
      if not is_binary(n) or n == "" do
        Error.raise!(:invalid_input, "tag spec needs a non-empty name")
      end
    end)

    if length(Enum.uniq(names)) != length(names) do
      Error.raise!(:invalid_input, "duplicate tag names in key ring definition")
    end

    :ok
  end

  defp param_name(%{"tag" => name}), do: name
  defp param_name(name), do: name

  @doc """
  Return a `Key` populated from a defined template.

  `tag_values` is a positional list, or a map `%{tag name => instance}`. A spec's
  fixed `"instance"` wins; under FK/2 a constant with no instance gets `""` and a
  standard tag with none raises `FragmentedKeys.Error` (`:bad_request`, spec 11.5).

  Options: `:group_id`.
  """
  def get_key_obj(ring, key, tag_values, opts \\ [])

  def get_key_obj(%__MODULE__{} = ring, key, tag_values, opts) when is_map(tag_values) do
    defn = fetch_definition!(ring, key)

    tags =
      Enum.map(defn.params, fn param ->
        {name, extra} = split_param(param, defn.globals)

        instance =
          Map.get(extra, "instance") || Map.get(tag_values, name) ||
            if(extra["type"] == "constant", do: "", else: nil)

        if is_nil(instance) do
          Error.raise!(:bad_request, "no instance for standard tag #{inspect(name)}")
        end

        tag(ring, name, instance, extra)
      end)

    build_key(ring, key, tags, opts)
  end

  def get_key_obj(%__MODULE__{} = ring, key, tag_values, opts) do
    defn = fetch_definition!(ring, key)
    params = defn.params

    if length(tag_values) != length(params) do
      raise ArgumentError,
            "Key #{inspect(key)} expects #{length(params)} tag values, got #{length(tag_values)}"
    end

    tags =
      Enum.zip(params, tag_values)
      |> Enum.map(fn {param, value} ->
        {name, extra} = split_param(param, defn.globals)
        tag(ring, name, Map.get(extra, "instance") || value, extra)
      end)

    build_key(ring, key, tags, opts)
  end

  defp fetch_definition!(ring, key) do
    case Map.get(ring.key_definitions, key) do
      nil -> raise ArgumentError, "Key #{inspect(key)} is not defined"
      defn -> defn
    end
  end

  defp split_param(name, globals) when is_binary(name), do: {name, globals}

  defp split_param(%{"tag" => name} = param_map, globals) do
    {name, param_map |> Map.delete("tag") |> Map.merge(globals)}
  end

  defp build_key(ring, key, tags, opts) do
    Key.new(key, tags,
      group_id: opts[:group_id],
      profile: ring.profile,
      epoch_prefix: ring.default_prefix
    )
  end

  @doc """
  Dynamic key object accessor.

  Supports `key_obj(ring, :users, ["val1", "val2"])` style access
  where `:users` or `"users"` matches a defined key name (case-insensitive).
  """
  def key_obj(%__MODULE__{} = ring, key_name, tag_values) when is_atom(key_name) do
    key_obj(ring, Atom.to_string(key_name), tag_values)
  end

  def key_obj(%__MODULE__{} = ring, key_name, tag_values) when is_binary(key_name) do
    matched =
      Enum.find(Map.keys(ring.key_definitions), fn defined ->
        String.downcase(defined) == String.downcase(key_name) ||
          String.downcase(defined) == String.downcase(String.replace(key_name, "_", ""))
      end)

    unless matched do
      raise ArgumentError, "No key defined matching #{inspect(key_name)}"
    end

    get_key_obj(ring, matched, tag_values)
  end
end
