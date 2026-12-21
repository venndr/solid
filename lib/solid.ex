defmodule Solid do
  @moduledoc """
  Solid is an implementation in Elixir of the [Liquid](https://shopify.github.io/liquid/) template language with
  strict parsing.
  """

  alias Solid.{Context, Parser, Renderer, RenderPlan}

  @doc """
  It sets up Solid with built-in matchers for basic types and creates local delegates to `render`,
  `render!`, `parse`, and `parse!` in your wrapper module.

  Use this macro to include Solid in your project with a default configuration.

  If you're not using the default configuration and wish to customise one or several of the basic
  matchers, refer to the documentation in the `Solid.Matcher.Builtins` module.

  Use the `:delegates` option to include only a subset of the delegates in your wrapper module. To
  exclude all delegates, pass `false` or the empty list.

  Use the `:nomatchers` option to exclude the bundled matchers.
  """
  @all_delegates [:render, :render!, :parse, :parse!]
  @type delegates :: :render | :render! | :parse | :parse!
  @type option :: {:delegates, list(delegates()) | boolean()} | {:nomatchers, any()}
  @type options :: list(option())
  @spec __using__(options()) :: Macro.t()
  defmacro __using__(options) do
    delegates =
      case Keyword.get(options, :delegates, @all_delegates) do
        true -> @all_delegates
        [_ | _] = v -> v
        _ -> []
      end

    matchers = not Keyword.has_key?(options, :nomatchers)

    quote do
      if unquote(matchers) do
        use Solid.Matcher.Builtins
      end

      if :render in unquote(delegates) do
        defdelegate render(template, values, options \\ []), to: Solid
      end

      if :render! in unquote(delegates) do
        defdelegate render!(template, values, options \\ []), to: Solid
      end

      if :parse in unquote(delegates) do
        defdelegate parse(text, options \\ []), to: Solid
      end

      if :parse! in unquote(delegates) do
        defdelegate parse!(text, options \\ []), to: Solid
      end
    end
  end

  @type errors :: [error]
  @type error ::
          Solid.UndefinedVariableError.t()
          | Solid.MatcherNotImplementedError.t()
          | Solid.UndefinedFilterError.t()
          | Solid.ArgumentError.t()
          | Solid.WrongFilterArityError.t()
          | Solid.FileSystem.Error.t()
          | Solid.TemplateError.t()

  defmodule Template do
    @moduledoc """
    A compiled template returned by `Solid.parse/2` or `Solid.parse!/2`.

    Reuse the template with different data and options in `Solid.render/3`.
    Treat its fields as internal and parse the source again if it changes.
    """

    @type rendered_data :: {:text, iodata()} | {:object, keyword()} | {:tag, list()}
    @type t :: %__MODULE__{
            parsed_template: Parser.parse_tree(),
            plan: RenderPlan.t() | nil,
            parser: module() | nil,
            tags: %{String.t() => module}
          }

    @enforce_keys [:parsed_template]
    defstruct [:parsed_template, :plan, :parser, tags: Solid.Tag.default_tags()]

    @doc false
    def new(entries), do: %__MODULE__{parsed_template: entries}
  end

  defmodule RenderError do
    @type t :: %__MODULE__{message: binary, errors: Solid.errors(), result: IO.chardata()}
    defexception [:message, :errors, :result]

    @impl true
    def message(%{message: message}) when is_binary(message), do: message

    def message(exception) do
      message = "#{length(exception.errors)} error(s) found while rendering"

      errors =
        exception.errors
        |> Enum.map(&Exception.message/1)
        |> Enum.join("\n")

      message <> "\n" <> errors
    end
  end

  defmodule ParserError do
    @type t :: %__MODULE__{
            reason: binary,
            meta: %{line: pos_integer, column: pos_integer},
            text: binary
          }
    defexception [:reason, :meta, :text]

    @impl true
    def message(%{text: text, reason: reason, meta: %{line: line, column: column}}) do
      line_size = String.length(to_string(line))
      "#{reason}\n#{line}: #{text}\n#{String.pad_leading("^", column + line_size + 2)}"
    end
  end

  defmodule TemplateError do
    @type t :: %__MODULE__{errors: [ParserError.t()]}
    defexception [:message, :line, :reason, :header, errors: []]

    @impl true
    def exception([reason, line, header]) when is_tuple(line) do
      %__MODULE__{
        message: "Reason: #{reason}, line: #{elem(line, 0)}, header: #{header}",
        reason: reason,
        line: line,
        header: header
      }
    end

    def exception(opts), do: struct!(__MODULE__, opts)

    @impl true
    def message(%{errors: [_ | _] = errors}),
      do: Enum.map_join(errors, "\n", &Exception.message/1)

    def message(%{message: message}), do: message
  end

  @doc """
  It generates the compiled template

  This function returns the compiled template or raises an error. Same options as `parse/2`
  """
  def parse!(text, opts \\ []) do
    case parse(text, opts) do
      {:ok, template} -> template
      {:error, template_error} -> raise template_error
    end
  end

  @doc """
  It generates the compiled template

  This function returns `{:ok, template}` if successfully parses the template, `{:error, template_error}` otherwise

  # Options

  - `parser` - A custom MG parser, usually built with `Solid.Parser.Base`.
  - `tags` - Override tags allowed during compilation. See `Solid.Tag.default_tags/0` for more information on the default set of tags
  - `filters_in_conditional_tags` - If `true`, enables filters inside `if`, `elsif`, and `unless` conditions (e.g. `{% if items | size > 0 %}`). Enabled by default for MG compatibility. Set to `false` to use the upstream grammar. This diverges from the original Liquid specification which does not support filters in conditional tags.

  """
  @spec parse(binary, keyword) :: {:ok, Template.t()} | {:error, TemplateError.t()}
  def parse(text, opts \\ []) do
    case Keyword.get(opts, :parser) do
      nil ->
        compile_template(text, opts, nil)

      Parser ->
        compile_template(text, opts, nil)

      Parser.Legacy ->
        legacy_template(text, Parser.Legacy)

      parser ->
        if Code.ensure_loaded?(parser) and function_exported?(parser, :__solid_excluded__, 0) do
          compile_template(text, opts, parser)
        else
          legacy_template(text, parser)
        end
    end
  end

  # Standalone NimbleParsec parsers return the original keyword tree.
  defp legacy_template(text, parser) do
    case parser.parse(text) do
      {:ok, tree, _, _, _, _} ->
        source = if parser != Parser.Legacy, do: parser
        {:ok, %Template{parsed_template: tree, parser: source}}

      {:error, reason, _, _, line, _} ->
        {:error, TemplateError.exception([reason, line, String.slice(text, 0..20)])}
    end
  end

  defp compile_template(text, opts, parser) do
    with {:ok, parse_tree} <- Parser.parse_template(text, opts) do
      tags = Keyword.get(opts, :tags, Solid.Tag.default_tags())
      plan = if tags == Solid.Tag.default_tags(), do: RenderPlan.compile(parse_tree)
      {:ok, %Template{parsed_template: parse_tree, plan: plan, tags: tags, parser: parser}}
    else
      {:error, errors} -> {:error, template_error(text, errors)}
    end
  end

  @doc false
  def template_error(text, errors) do
    lines = String.splitter(text, "\n")

    errors =
      Enum.map(errors, fn {reason, meta} ->
        %ParserError{text: Enum.at(lines, meta[:line] - 1), reason: reason, meta: meta}
      end)

    [%{reason: reason, meta: %{line: line}} | _] = errors
    header = String.slice(text, 0..20)

    start =
      text
      |> String.splitter("\n")
      |> Enum.take(line - 1)
      |> Enum.reduce(0, &(byte_size(&1) + 1 + &2))

    error = TemplateError.exception([reason, {line, start}, header])
    %{error | errors: errors}
  end

  @doc """
  It renders the compiled template using a map with vars

  Same options as `render/3`
  """
  @spec render!(Template.t(), map, keyword) :: IO.chardata() | no_return
  def render!(%Template{} = template, hash, options \\ []) do
    case render_template(template, hash, options, :mg) do
      {:ok, result, []} -> result
      {:ok, result, errors} -> raise_render(errors, result)
      {:error, errors, result} -> raise_render(errors, result)
    end
  end

  defp raise_render(errors, result) do
    message = Exception.message(%RenderError{errors: errors, result: result})
    raise RenderError, message: message, errors: Enum.map(errors, &legacy_error/1), result: result
  end

  @doc """
  Renders a template with the MG API. Returns `{:ok, output}` or
  `{:error, errors, partial_output}`. Use `IO.chardata_to_string/1` if the
  output includes Unicode code points from a legacy `raw` block.

  ## Options

  - `file_system`: a tuple of {FileSystemModule, options} for the `render` and legacy `include` tags. The default `Solid.BlankFileSystem` returns an error. Use `Solid.LocalFileSystem` or implement `Solid.FileSystem` to supply partials.

  - `cache_module`: a `Solid.Caching` adapter for parsed partials. By default, identical
    sources can share a parse result within a render. Pass `Solid.Caching.NoCache` to
    parse each returned source string separately. For an in-memory file system,
    see `Solid.FileSystem.prepare/1`.

  - `custom_filters`: a module name where additional filters are defined. The base filters (those from `Solid.StandardFilter`) still can be used, however, custom filters always take precedence. May also be a function that receives the filter name and the arguments and must return `{:ok, term} | :error`.

  - `strict_variables`: if `true`, it collects an error when a variable is referenced in the template, but not given in the map

  - `strict_filters`: if `true`, it collects an error when a filter is referenced in the template, but not built-in or provided via `custom_filters`

  - `matcher_module`: a module to replace `Solid.Matcher` when resolving variables. It is called
  with the scope a variable is looked up in and the variable's full path. It is asked about a loop
  or `assign`ed variable only when that scope holds the name, and about every name in the render
  data. See the README for an example.

  ## Example

  fs = Solid.LocalFileSystem.new("/path/to/template/dir/")
  Solid.render(template, vars, [file_system: {Solid.LocalFileSystem, fs}])
  """
  @spec render(Template.t(), map | Context.t(), keyword) ::
          {:ok, IO.chardata()} | {:error, errors, IO.chardata()}
  @spec render(Parser.parse_tree(), Context.t(), keyword) :: {iolist, Context.t()}
  def render(template_or_text, values, options \\ [])

  def render(%Template{} = template, data, options) do
    case render_template(template, data, options, :mg) do
      {:ok, result, []} -> {:ok, result}
      {:ok, result, errors} -> {:error, Enum.map(errors, &legacy_error/1), result}
      {:error, errors, result} -> {:error, Enum.map(errors, &legacy_error/1), result}
    end
  end

  def render(entries, %Context{} = context, options) do
    {output, inner} = Renderer.render(List.wrap(entries), %{context | render_mode: :mg}, options)
    {output, %{inner | render_mode: context.render_mode}}
  end

  # The original exceptions contained only the name. The diagnostic API
  # retains source locations and the full expression from the upstream parser.
  defp legacy_error(%Solid.UndefinedVariableError{variable: key}),
    do: %Solid.UndefinedVariableError{variable: key}

  defp legacy_error(%Solid.UndefinedFilterError{filter: name}),
    do: %Solid.UndefinedFilterError{filter: name}

  defp legacy_error(error), do: error

  @doc """
  Renders with upstream diagnostics. Returns {:ok, output, errors} in
  permissive mode or {:error, errors, output} for strict failures.
  """
  @spec render_with_errors(Template.t(), map, keyword) ::
          {:ok, result :: iolist, errors} | {:error, errors, partial_result :: iolist}
  @spec render_with_errors(Parser.parse_tree(), Context.t(), keyword) :: {iolist, Context.t()}
  def render_with_errors(template_or_text, values, options \\ [])

  def render_with_errors(%Template{} = template, data, options),
    do: render_template(template, data, options, :liquid)

  def render_with_errors(text, context = %Context{}, options) do
    Renderer.render(List.wrap(text), context, options)
  end

  @doc false
  def render_template(
        %Template{parsed_template: [%Solid.Text{text: text}]},
        values,
        _options,
        mode
      )
      when not is_struct(values, Context) or values.errors == [] do
    {:ok, [Renderer.text(text, mode)], []}
  end

  def render_template(%Template{} = template, data, options, render_mode) do
    tags = Map.get(template, :tags, Solid.Tag.default_tags())

    options =
      case Map.get(template, :parser) do
        nil -> options
        parser -> Keyword.put_new(options, :parser, parser)
      end

    {matcher, options} = render_options(options)

    context =
      case data do
        %Context{} ->
          %{
            data
            | matcher_module: matcher,
              matcher_options: options,
              tags: tags,
              partials: nil,
              render_mode: render_mode
          }

        _ ->
          %Context{
            counter_vars: data,
            render_mode: render_mode,
            matcher_module: matcher,
            matcher_options: options,
            tags: tags
          }
      end

    {entries, context} = RenderPlan.select(template, context, options)
    {result, context} = Renderer.render(entries, context, options)

    process_result(result, context, options)
  catch
    {exp, result, context} when exp in [:break_exp, :continue_exp] ->
      process_result(result, context, options)
  end

  # Resolve the caller's options once, including for any nested partials.
  defp render_options([]), do: {Solid.Matcher, default_filters([])}
  defp render_options([{:file_system, _}] = opts), do: {Solid.Matcher, default_filters(opts)}

  defp render_options(opts) do
    matcher = Keyword.get(opts, :matcher_module, Solid.Matcher)
    {matcher, if(Keyword.has_key?(opts, :custom_filters), do: opts, else: default_filters(opts))}
  end

  defp default_filters(opts) do
    case Application.get_env(:solid, :custom_filters) do
      nil -> opts
      custom -> [{:custom_filters, custom} | opts]
    end
  end

  defp process_result(result, %{errors: []}, _options), do: {:ok, result, []}

  defp process_result(result, context, options) do
    if strict_errors?(context.errors, options) do
      {:error, Enum.reverse(context.errors), result}
    else
      {:ok, result, Enum.reverse(context.errors)}
    end
  end

  defp strict_errors?(errors, options) do
    variable_errors? =
      Enum.any?(errors, fn
        %Solid.UndefinedVariableError{} -> true
        %Solid.MatcherNotImplementedError{} -> true
        _ -> false
      end)

    filter_errors? = Enum.any?(errors, &match?(%Solid.UndefinedFilterError{}, &1))

    (options[:strict_variables] == true && variable_errors?) ||
      (options[:strict_filters] == true && filter_errors?)
  end
end
