defmodule Solid.Partial do
  @moduledoc false

  alias Solid.{Argument, Context}

  # Always ask the file system for the current source, even on a cache hit.
  # Both tags inherit the caller's set of allowed tags.
  def load(name, loc, context, options) do
    {file_system, instance} = options[:file_system] || {Solid.BlankFileSystem, nil}
    options = Keyword.put(options, :tags, context.tags)

    case file_system.read_template_file(name, instance) do
      {:ok, source} ->
        case fetch(source, Keyword.get(options, :cache_module, Solid.Caching.NoCache), options) do
          {:ok, template} -> {:ok, template, options}
          {:error, error} -> {:error, [], Context.put_errors(context, error)}
        end

      {:error, error} ->
        error = if Map.has_key?(error, :loc), do: %{error | loc: loc}, else: error

        {:error, "This liquid context does not allow includes.",
         Context.put_errors(context, error)}
    end
  end

  defp fetch(source, Solid.Caching.NoCache, options), do: Solid.parse(source, options)

  defp fetch(source, cache, options) do
    # Keep the existing key for default parsing. A partial compiled with custom
    # tags or conditional filters must not bypass a different caller's policy.
    key_input =
      if options[:tags] == Solid.Tag.default_tags() and !options[:filters_in_conditional_tags] do
        source
      else
        :erlang.term_to_binary({source, options[:tags], options[:filters_in_conditional_tags]})
      end

    key = :crypto.hash(:md5, key_input) |> Base.encode16(case: :lower)

    case cache.get(key) do
      {:ok, template} ->
        {:ok, template}

      {:error, :not_found} ->
        with {:ok, template} <- Solid.parse(source, options) do
          cache.put(key, template)
          {:ok, template}
        end
    end
  end

  def bindings(arguments, context, options) do
    Enum.reduce(arguments, {%{}, context}, fn {key, arg}, {vars, context} ->
      {:ok, value, context} = Argument.get(arg, context, [], options)
      {Map.put(vars, key, value), context}
    end)
  end

  def render(template, inner, context, options) do
    case Solid.render(template, inner, options) do
      {:ok, text, []} -> {text, context}
      {:ok, text, errors} -> {text, Context.put_errors(context, Enum.reverse(errors))}
      {:error, errors, text} -> {text, Context.put_errors(context, Enum.reverse(errors))}
    end
  end
end
