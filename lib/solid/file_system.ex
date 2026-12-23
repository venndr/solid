defmodule Solid.FileSystem do
  @moduledoc """
  A file system retrieves partials for the `render` and `include` tags.

  You can implement a module that retrieve templates from the database, from the file system using a different path structure, you can provide them as hard-coded inline strings, or any manner that you see fit.

  You can add additional instance variables, arguments, or methods as needed.

  Example:

  ```elixir
  file_system = Solid.LocalFileSystem.new(template_path)
  text = Solid.render!(template, %{}, file_system: {Solid.LocalFileSystem, file_system})
  ```

  This will render the template with a LocalFileSystem implementation rooted at 'template_path'.
  """

  defmodule Prepared do
    @moduledoc false
    @enforce_keys [:source, :parsed, :result]
    defstruct [:source, :parsed, :result, :parser, :grammar]
  end

  @opaque prepared :: %Prepared{source: binary(), parsed: term(), result: term()}

  @callback read_template_file(binary(), options :: any()) ::
              String.t() | prepared() | {:ok, String.t() | prepared()} | {:error, Exception.t()}

  @doc false
  def read(module, name, instance) do
    case module.read_template_file(name, instance) do
      source when is_binary(source) or is_struct(source, Prepared) -> {:ok, source}
      result -> result
    end
  rescue
    error in Solid.FileSystem.Error -> {:error, error}
  end

  @doc """
  Prepare a map of partial sources once for an in-memory file system.

  Use the result in place of the source map. The file system may return
  either the prepared value or `{:ok, value}`. Pass the same parser and tag
  options used for rendering. A different grammar uses the original source.
  Parse errors are only reported when the partial is used.
  """
  @spec prepare(%{binary() => binary()}, keyword()) :: %{binary() => prepared()}
  def prepare(templates, opts \\ []) do
    grammar = grammar(opts)
    parser = opts[:parser] || Solid.Parser

    Map.new(templates, fn {name, source} ->
      parsed = Solid.parse(source, opts)

      result =
        with nil <- grammar,
             {:ok, template} <- parsed do
          {:ok, Solid.RenderPlan.partial(template)}
        else
          _ -> parsed
        end

      {name,
       %Prepared{source: source, parser: parser, grammar: grammar, parsed: parsed, result: result}}
    end)
  end

  # Only the default grammar may use an inlined render plan. Reuse an
  # ordinary parsed template if the caller specified the same grammar.
  @doc false
  def grammar(parser: parser) when is_atom(parser) and parser not in [nil, false, Solid.Parser],
    do: parser

  def grammar(opts) do
    parser = opts[:parser] || Solid.Parser
    tags = opts[:tags] || Solid.Tag.default_tags()
    mg = Keyword.get(opts, :mg_syntax, true)
    conditionals = Keyword.get(opts, :filters_in_conditional_tags, mg)

    cond do
      mg != true -> {:liquid, parser, tags, conditionals}
      tags != Solid.Tag.default_tags() or conditionals != true -> {parser, tags, conditionals}
      parser != Solid.Parser -> parser
      true -> nil
    end
  end

  defmodule Error do
    @type t :: %__MODULE__{}
    defexception [:reason, :loc]

    @impl true
    def message(%__MODULE__{reason: reason}) when is_binary(reason), do: reason
    def message(%__MODULE__{reason: reason}), do: inspect(reason)
  end
end

defmodule Solid.BlankFileSystem do
  @moduledoc """
  The default file system rejects all partials.
  """
  @behaviour Solid.FileSystem

  @impl true
  def read_template_file(_template_path, _opts) do
    raise Solid.FileSystem.Error, reason: "This solid context does not allow includes."
  end
end

defmodule Solid.LocalFileSystem do
  @moduledoc """
  This implements an abstract file system which retrieves template files named in a manner similar to Liquid.
  ie. with the template name prefixed with an underscore. The extension ".liquid" is also added.

  For security reasons, template paths are only allowed to contain letters, numbers, and underscore.

  **Example:**

      file_system = Solid.LocalFileSystem.new("/some/path")

      Solid.LocalFileSystem.full_path(file_system, "mypartial")
      # => "/some/path/_mypartial.liquid"

      Solid.LocalFileSystem.full_path(file_system,"dir/mypartial")
      # => "/some/path/dir/_mypartial.liquid"

  Optionally in the second argument you can specify a custom pattern for template filenames.
  `%s` will be replaced with template basename
  Default pattern is "_%s.liquid".

  **Example:**

      file_system = Solid.LocalFileSystem.new("/some/path", "%s.html")

      Solid.LocalFileSystem.full_path( "index", file_system)
      # => "/some/path/index.html"

  """
  defstruct [:root, :pattern]
  @behaviour Solid.FileSystem

  def new(root, pattern \\ "_%s.liquid") do
    %__MODULE__{
      root: root,
      pattern: pattern
    }
  end

  @impl true
  def read_template_file(template_path, file_system) do
    path = full_path(template_path, file_system)

    case File.read(path) do
      {:ok, source} ->
        source

      {:error, reason} ->
        if File.exists?(path) do
          raise File.Error, reason: reason, action: "read file", path: path
        else
          raise Solid.FileSystem.Error, reason: "No such template '#{template_path}'"
        end
    end
  end

  def full_path(template_path, file_system) do
    if String.match?(template_path, ~r{^[^./][a-zA-Z0-9_/-]+$}) do
      template_name = String.replace(file_system.pattern, "%s", Path.basename(template_path))

      full_path =
        if String.contains?(template_path, "/") do
          file_system.root
          |> Path.join(Path.dirname(template_path))
          |> Path.join(template_name)
          |> Path.expand()
        else
          file_system.root
          |> Path.join(template_name)
          |> Path.expand()
        end

      if String.starts_with?(full_path, Path.expand(file_system.root)) do
        full_path
      else
        raise Solid.FileSystem.Error, reason: "Illegal template path '#{Path.expand(full_path)}'"
      end
    else
      raise Solid.FileSystem.Error, reason: "Illegal template name '#{template_path}'"
    end
  end
end
