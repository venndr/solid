defmodule Solid.MGRenderPlanTest do
  use ExUnit.Case, async: true
  import Solid.Sigil

  defmodule Filters do
    def upcase(value, opts), do: "#{opts[:request]}/#{value}"
    def upcase(_), do: raise("the arity with options takes precedence")
    def append(_, _, _), do: raise(ArgumentError)
    def append(value, suffix), do: "#{value}--#{suffix}"
    def custom_only(value), do: "<#{value}>"
    def opts_only(value, opts), do: "#{opts[:prefix]}:#{value}"
    def fail_arg(_value), do: raise(ArgumentError, "bad arg")
    def empty_retry(value) when is_binary(value), do: "retried:" <> value
    def empty_retry(value, _opts) when is_binary(value), do: "retried:" <> value
    def undef_boom(_x), do: apply(Map, :does_not_exist, [])
    def undef_boom(_x, _y, _z), do: :ok
    def undef_opts_boom(_x, _opts), do: apply(Map, :does_not_exist, [])
    def undef_retry_boom(_x, _opts), do: raise(ArgumentError)
    def undef_retry_boom(_x), do: apply(Map, :does_not_exist, [])
  end

  defmodule PrebuiltFilters do
    def __solid_filter_table__ do
      %{
        {:upcase, 1} => {:custom, &__MODULE__.upcase/1},
        {"upcase", 1} => {:custom, &__MODULE__.upcase/1},
        {:rp_yell, 1} => {:custom_opts, &__MODULE__.rp_yell/2},
        {"rp_yell", 1} => {:custom_opts, &__MODULE__.rp_yell/2},
        {:bang, 1} => {:custom_opts_retry, &__MODULE__.bang/2, &__MODULE__.bang/1},
        {"bang", 1} => {:custom_opts_retry, &__MODULE__.bang/2, &__MODULE__.bang/1}
      }
    end

    def upcase(v), do: "T:" <> to_string(v)
    def rp_yell(v, opts), do: "#{opts[:tag]}:#{v}"
    def bang(_v, _opts), do: raise(ArgumentError)
    def bang(v), do: "#{v}!"
  end

  defmodule Matcher do
    def match(_, ["request"], opts), do: {:ok, opts[:request]}
    def match(map, keys, opts), do: Solid.Matcher.match(map, keys, opts)
  end

  defmodule SpyMatcher do
    def match(map, keys, opts) do
      if pid = opts[:spy], do: send(pid, {:match, map, keys})
      Solid.Matcher.match(map, keys, opts)
    end
  end

  defmodule Item do
    defstruct [:name, :price]

    defimpl Solid.Matcher do
      def match(%Item{} = item, ["name"], _opts), do: {:ok, item.name}
      def match(%Item{} = item, ["price"], _opts), do: {:ok, item.price}
      def match(%Item{} = item, [], _opts), do: {:ok, item.name}
      def match(_, _, _), do: {:error, :not_found}
    end
  end

  defmodule RootDoc do
    defstruct [:title, :author, :size]

    defimpl Solid.Matcher do
      def match(%RootDoc{} = doc, ["title"], opts) do
        if pid = opts[:spy], do: send(pid, {:doc_match, ["title"]})
        {:ok, doc.title}
      end

      def match(%RootDoc{} = doc, ["author"], opts) do
        if pid = opts[:spy], do: send(pid, {:doc_match, ["author"]})
        {:ok, doc.author}
      end

      def match(%RootDoc{} = doc, ["size"], _opts), do: {:ok, doc.size}
      def match(%RootDoc{} = doc, [], _opts), do: {:ok, doc}
      def match(_, _, _), do: {:error, :not_found}
    end
  end

  defmodule BindingReader do
    @enforce_keys [:loc]
    defstruct [:loc]
    @behaviour Solid.Tag

    @impl true
    def parse("read_binding", loc, context) do
      with {:ok, [{:end, _}], context} <- Solid.Lexer.tokenize_tag_end(context) do
        {:ok, %__MODULE__{loc: loc}, context}
      end
    end

    defimpl Solid.Renderable do
      def render(_tag, context, _opts) do
        bindings = Solid.Context.include_bindings(context)
        src = Solid.Context.get_include_binding(context, "src")
        fallback = Solid.Context.get_include_binding(context, "missing", "none")
        {"#{map_size(bindings)}:#{src}:#{fallback}", context}
      end
    end
  end

  defmodule BundleCustomFilters do
    def upcase(value, opts), do: "#{opts[:prefix] || "B"}:" <> String.upcase(to_string(value))
    def badge(value), do: "[#{value}]"
    def wrap(_value, _sep, _opts), do: raise(ArgumentError)
    def wrap(value, sep), do: "#{sep}#{value}#{sep}"
  end

  defmodule CompiledBundleFilters do
    use Solid.CompiledFilters, custom: BundleCustomFilters
  end

  defmodule CustomBaseParser do
    use Solid.Parser.Base, custom_tags: []
  end

  defmodule WrappedBundleFS do
    @behaviour Solid.FileSystem
    @impl true
    def read_template_file(name, bundle), do: Solid.Bundle.read_template_file(name, bundle)
  end

  defmodule Files do
    @behaviour Solid.FileSystem
    @impl true
    def read_template_file(name, files) do
      if pid = Process.get(:fs_spy), do: send(pid, {:fs_read, name})
      Map.fetch!(files, name)
    end
  end

  test "old cached templates and sigils keep the public tree and exact iolist" do
    template = ~LIQUID"A{{ x | upcase | append: '!' }}B"
    data = %{"x" => "hi"}

    old_template =
      template |> Map.delete(:plan) |> :erlang.term_to_binary() |> :erlang.binary_to_term()

    assert {:ok, [["A"], "HI!", ["B"]]} = Solid.render(old_template, data)
    assert Solid.render(template, data) === Solid.render(old_template, data)

    old_v2 = %{template | plan_version: 2, plan: [{:out, {:get, "x", []}}]}
    assert Solid.render(old_v2, data) === Solid.render(old_template, data)

    # Until v0.21.7 every template held a copy of the default tags
    old_template = %{template | tags: Solid.Tag.default_tags()}
    start = &Solid.RenderPlan.start(&1, data, [], :mg)
    assert start.(template) === start.(old_template)

    # Older serialized Context structs without :map_matcher or :settings keep working
    old_ctx =
      %Solid.Context{counter_vars: data}
      |> Map.delete(:map_matcher)
      |> Map.delete(:settings)
      |> :erlang.term_to_binary()
      |> :erlang.binary_to_term()

    assert Solid.render(template, old_ctx, []) === Solid.render(template, data)

    assert {output, %Solid.Context{}} =
             Solid.render(template.parsed_template, %Solid.Context{counter_vars: data}, [])

    assert Solid.render!(template, data) === output
  end

  test "the same template respects the matcher, filter overrides and options for each render" do
    template = Solid.parse!("{{ request | upcase | append: '!' }}")
    data = %{"request" => "from data"}
    assert Solid.render!(template, data) == ["FROM DATA!"]

    for request <- ["a", "b"] do
      opts = [matcher_module: Matcher, custom_filters: Filters, request: request]
      assert Solid.render!(template, data, opts) == ["#{request}/#{request}--!"]

      assert Solid.render(template, data, opts) ===
               Solid.render(%{template | plan: nil}, data, opts)

      assert Solid.render!(template, data, Keyword.delete(opts, :matcher_module)) ==
               ["#{request}/from data--!"]
    end

    assert Solid.render!(template, data) == ["FROM DATA!"]
  end

  test "strict_filters, custom filter overrides, opts_retry, callbacks, and __solid_filter_table__/0" do
    source =
      "{{ x | upcase }}|{{ x | custom_only }}|{{ x | opts_only }}|{{ x | fail_arg }}|{{ x | append: '!' }}|{{ x | nope }}"

    template = Solid.parse!(source)
    data = %{"x" => "hi"}

    for strict? <- [false, true] do
      opts = [custom_filters: Filters, request: "r", prefix: "p", strict_filters: strict?]

      assert Solid.render(template, data, opts) ===
               Solid.render(%{template | plan: nil}, data, opts)

      assert Solid.render_with_errors(template, data, opts) ===
               Solid.render_with_errors(%{template | plan: nil}, data, opts)
    end

    # Custom ArgumentError in MG becomes UndefinedFilterError when strict, never falls through to built-in
    arg_err_tpl = Solid.parse!("{{ x | fail_arg }}")

    assert {:error, [%Solid.UndefinedFilterError{filter: "fail_arg"}], ["hi"]} =
             Solid.render(arg_err_tpl, data, custom_filters: Filters, strict_filters: true)

    assert {:ok, ["hi"]} =
             Solid.render(arg_err_tpl, data, custom_filters: Filters, strict_filters: false)

    # Prebuilt __solid_filter_table__/0 module
    prebuilt = Solid.parse!("{{ x | upcase }}|{{ x | rp_yell }}|{{ x | bang }}")
    opts = [custom_filters: PrebuiltFilters, tag: "K"]

    assert Solid.render(prebuilt, data, opts) ===
             Solid.render(%{prebuilt | plan: nil}, data, opts)

    assert IO.iodata_to_binary(Solid.render!(prebuilt, data, opts)) == "T:hi|K:hi|hi!"

    # 2-arity callback
    cb = fn
      "rp_yell", [v] -> {:ok, String.upcase(to_string(v)) <> "!!"}
      _, _ -> :error
    end

    cb_tpl = Solid.parse!("{{ x | rp_yell }}|{{ x | upcase }}|{{ x | nope }}")
    cb_opts = [custom_filters: cb, strict_filters: true]

    assert Solid.render(cb_tpl, data, cb_opts) ===
             Solid.render(%{cb_tpl | plan: nil}, data, cb_opts)

    assert {:error, [%Solid.UndefinedFilterError{filter: "nope"}], body} =
             Solid.render(cb_tpl, data, cb_opts)

    assert IO.iodata_to_binary(body) == "HI!!|HI|hi"

    # In-memory dynamic filter module is not cached in :persistent_term
    [{dyn_mod, _}] =
      Code.compile_string("""
      defmodule Solid.MGRenderPlanTest.DynFilters do
        def dyn_tag(v), do: "D1:" <> to_string(v)
      end
      """)

    dyn_tpl = Solid.parse!("{{ x | dyn_tag }}")
    assert IO.iodata_to_binary(Solid.render!(dyn_tpl, data, custom_filters: dyn_mod)) == "D1:hi"
    assert :persistent_term.get({Solid.RenderPlan, :filter_table, dyn_mod}, :absent) == :absent

    # MG :empty retry on ArithmeticError/FunctionClauseError/Protocol.UndefinedError
    empty_tpl = Solid.parse!("{{ empty | empty_retry }}")

    assert Solid.render(empty_tpl, %{}, custom_filters: Filters) ===
             Solid.render(%{empty_tpl | plan: nil}, %{}, custom_filters: Filters)

    assert IO.iodata_to_binary(Solid.render!(empty_tpl, %{}, custom_filters: Filters)) ==
             "retried:"

    # UndefinedFunctionError inside custom filters matches WrongFilterArityError in Liquid mode
    for filter <- ["undef_boom", "undef_opts_boom", "undef_retry_boom"] do
      u_tpl = Solid.parse!("{{ x | #{filter} }}")
      u_opts = [custom_filters: Filters]

      assert Solid.render_with_errors(u_tpl, data, u_opts) ===
               Solid.render_with_errors(%{u_tpl | plan: nil}, data, u_opts)

      assert {:ok, _, [%Solid.WrongFilterArityError{}]} =
               Solid.render_with_errors(u_tpl, data, u_opts)

      assert Solid.render(u_tpl, data, u_opts) ===
               Solid.render(%{u_tpl | plan: nil}, data, u_opts)
    end

    # 3-tuple callback error {:error, err, val} in MG mode matches plan: nil
    cb3 = fn
      "cb_err", [v] -> {:error, %Solid.ArgumentError{message: "bad"}, v}
      "upcase", [v] -> {:error, %Solid.ArgumentError{message: "bad_up"}, v}
      _, _ -> :error
    end

    for src <- ["{{ x | cb_err }}", "{{ x | upcase }}"] do
      cb3_tpl = Solid.parse!(src)
      cb3_opts = [custom_filters: cb3]

      assert Solid.render(cb3_tpl, data, cb3_opts) ===
               Solid.render(%{cb3_tpl | plan: nil}, data, cb3_opts)

      assert {:error, [%Solid.ArgumentError{}], ["hi"]} =
               Solid.render(cb3_tpl, data, cb3_opts)
    end

    # Explicit custom_filters: nil skips app env in filter_config/1
    assert {nil, false} = Solid.RenderPlan.filter_config(custom_filters: nil)

    # Property filter on struct list keeps exact MG parity
    prop_tpl = Solid.parse!("{% assign found = items | find: 'name', 'b' %}{{ found.price }}")
    prop_data = %{"items" => [%Item{name: "a", price: 1}, %Item{name: "b", price: 2}]}
    assert Solid.render(prop_tpl, prop_data) === Solid.render(%{prop_tpl | plan: nil}, prop_data)

    # Named-only filter compiles and matches; mixed positional+named falls back cleanly
    named_tpl =
      Solid.parse!(
        "{{ flag | default: allow_false: true }}|{{ flag | default: 'x', allow_false: true }}"
      )

    for flag <- [false, nil, "ok"] do
      assert Solid.render(named_tpl, %{"flag" => flag}) ===
               Solid.render(%{named_tpl | plan: nil}, %{"flag" => flag})
    end
  end

  test "if_and with file_system keeps settings populated and plan path active" do
    files = %{"inner" => "{% if a and b %}{{ a }}{{ b }}{% endif %}"}
    page = Solid.parse!("{% if a and b %}{% include 'inner' %}{% endif %}")
    data = %{"a" => "A", "b" => "B"}
    opts = [file_system: {Files, files}]

    {_entries, ctx} = Solid.RenderPlan.start(page, data, opts, :mg)
    assert {^opts, :builtin, :none, {nil, false}, _shared} = ctx.settings
    assert ctx.partials != nil
    assert Solid.render(page, data, opts) === Solid.render(%{page | plan: nil}, data, opts)
    assert IO.iodata_to_binary(Solid.render!(page, data, opts)) == "AB"

    # Non-builtin shared.builtin? == false is preserved lazily on settings
    {_, host_ctx} = Solid.RenderPlan.start(page, data, [matcher_module: SpyMatcher] ++ opts, :mg)
    {_, :mg_host, :none, {nil, false}, false} = host_ctx.settings
  end

  test "strict render errors keep right-to-left evaluation and unsuppressed filter errors" do
    template = Solid.parse!("{% if a and b or c %}x{% endif %}{{ d | unknown }}")

    assert {:error, errors, ["", ""]} =
             Solid.render(template, %{}, strict_filters: true, strict_variables: true)

    assert [
             %Solid.UndefinedVariableError{variable: ["c"]},
             %Solid.UndefinedVariableError{variable: ["b"]},
             %Solid.UndefinedVariableError{variable: ["a"]},
             %Solid.UndefinedVariableError{variable: ["d"]},
             %Solid.UndefinedFilterError{filter: "unknown"}
           ] = errors
  end

  test "and/or evaluate right-to-left under spy matchers in MG and short-circuit in Liquid" do
    template = Solid.parse!("{% if a and b or c %}Y{% else %}N{% endif %}")
    data = %{"a" => false, "b" => true, "c" => false}

    drain = fn ->
      Stream.repeatedly(fn ->
        receive do
          {:match, _, keys} -> keys
        after
          0 -> :done
        end
      end)
      |> Enum.take_while(&(&1 != :done))
    end

    drain.()
    plan_res = Solid.render(template, data, matcher_module: SpyMatcher, spy: self())
    plan_calls = drain.()

    tree_res =
      Solid.render(%{template | plan: nil}, data, matcher_module: SpyMatcher, spy: self())

    tree_calls = drain.()

    assert plan_res === tree_res
    assert plan_calls === tree_calls
    # Right-to-left order: c, b, a (each across 3 scopes)
    assert Enum.uniq(plan_calls) == [["c"], ["b"], ["a"]]

    # Condition with filter in MG also evaluates right-to-left
    filt_cond = Solid.parse!("{% if a | upcase and b | upcase %}Y{% else %}N{% endif %}")
    drain.()
    p_res = Solid.render(filt_cond, data, matcher_module: SpyMatcher, spy: self())
    p_calls = drain.()
    t_res = Solid.render(%{filt_cond | plan: nil}, data, matcher_module: SpyMatcher, spy: self())
    t_calls = drain.()
    assert p_res === t_res
    assert p_calls === t_calls
    assert Enum.uniq(p_calls) == [["b"], ["a"]]

    # Liquid short-circuits left-to-right (never reads b when a is false)
    drain.()
    liq_tpl = Solid.parse!("{% if a and b %}Y{% else %}N{% endif %}")

    assert Solid.render_with_errors(liq_tpl, data, matcher_module: SpyMatcher, spy: self()) ===
             Solid.render_with_errors(%{liq_tpl | plan: nil}, data,
               matcher_module: SpyMatcher,
               spy: self()
             )

    liq_calls = drain.()
    assert Enum.uniq(liq_calls) == [["a"]]
  end

  test "elsif empty branches and Liquid on_false error discarding match AST exactly" do
    for source <- [
          "{% if a %}{% elsif b %}{% elsif c %}C{% endif %}",
          "{% if a %}{% elsif b %}{% else %}{% endif %}",
          "{% unless a %}{% elsif b %}B{% endunless %}",
          "{% if a == 1 %}{% elsif b < 2 %}B{% else %}E{% endif %}",
          "{% if x | divided_by: 0 %}A{% elsif b %}B{% endif %}"
        ],
        data <- [
          %{"a" => false, "b" => false, "c" => false, "x" => 1},
          %{"a" => false, "b" => true, "c" => false, "x" => 1},
          %{"a" => "str", "b" => "str", "c" => false, "x" => 1}
        ] do
      template = Solid.parse!(source)
      assert Solid.render(template, data) === Solid.render(%{template | plan: nil}, data)

      assert Solid.render_with_errors(template, data) ===
               Solid.render_with_errors(%{template | plan: nil}, data)
    end
  end

  test "multi-arg includes, parent override, dynamic names, render tag, and dynamic for ranges" do
    files = %{
      "card" => "{{ a }}|{{ b }}|{{ parent.root }}",
      "dyn" => "{{ x }}:{{ y }}"
    }

    opts = [file_system: {Files, files}]

    sources = [
      "{% include 'card', a: x, b: 'two' %}",
      "{% include 'card', a: x, a: 'override', b: y %}",
      "{% include 'card', parent: 'ignored', a: 'one', b: y %}",
      "{% include 'card', parent: x, a: y, b: 'z' %}",
      "{% include name, x: x, y: 'lit' %}",
      "{% include bad_name, x: 1 %}",
      "{% render 'card', a: x, b: 'r' %}",
      "{% for i in (lo..hi) %}{{ i }}{% endfor %}",
      "{% for i in (hi..lo) %}{{ i }}{% endfor %}"
    ]

    data = %{
      "root" => "R",
      "x" => "X",
      "y" => "Y",
      "name" => "dyn",
      "bad_name" => 42,
      "lo" => 1,
      "hi" => 3
    }

    for source <- sources do
      template = Solid.parse!(source)

      assert Solid.render(template, data, opts) ===
               Solid.render(%{template | plan: nil}, data, opts)

      assert Solid.render_with_errors(template, data, opts) ===
               Solid.render_with_errors(%{template | plan: nil}, data, opts)
    end
  end

  test "custom tags always compile a plan and Solid.Template.recompile/1 rebuilds after rewrite" do
    tags =
      Solid.Tag.default_tags()
      |> Map.put("current_line", CustomTags.CurrentLine)
      |> Map.put("read_binding", BindingReader)

    tpl = Solid.parse!("A{% current_line %}B{{ x }}", tags: tags)
    assert is_list(tpl.plan)
    assert tpl.plan_version == Solid.RenderPlan.version()
    assert Solid.render(tpl, %{"x" => "1"}) === Solid.render(%{tpl | plan: nil}, %{"x" => "1"})
    assert IO.iodata_to_binary(Solid.render!(tpl, %{"x" => "1"})) == "A1B1"

    rewritten =
      %{tpl | parsed_template: [%Solid.Text{loc: nil, text: "REWRITTEN"}]}
      |> Solid.Template.recompile()

    assert rewritten.plan_version == Solid.RenderPlan.version()
    assert IO.iodata_to_binary(Solid.render!(rewritten, %{"x" => "1"})) == "REWRITTEN"

    # Struct root data on RenderPlan
    doc_tpl = Solid.parse!("{{ title }} by {{ author }}")
    doc = %RootDoc{title: "Guide", author: "Ada"}
    assert Solid.render(doc_tpl, doc) === Solid.render(%{doc_tpl | plan: nil}, doc)

    assert Solid.render_with_errors(doc_tpl, doc) ===
             Solid.render_with_errors(%{doc_tpl | plan: nil}, doc)
  end

  test "fast_scopes: true skips empty local scopes and exposes include_bindings/1 and get_include_binding/2" do
    tags = Map.put(Solid.Tag.default_tags(), "read_binding", BindingReader)

    files = %{
      "outer" =>
        "{% assign local = 'L' %}{{ local }}|{{ src }}|{{ title }}|{% read_binding %}|{% include 'inner', alt: 'A' %}",
      "inner" => "{{ src }}|{{ alt }}|{{ parent.src }}|{{ title }}|{% render 'iso', only: 'O' %}",
      "iso" => "{% read_binding %}|{{ only }}"
    }

    page = Solid.parse!("{% include 'outer', src: 'hero.png' %}", tags: tags)
    doc = %RootDoc{title: "Home", author: "Ada"}

    drain_doc = fn ->
      Stream.repeatedly(fn ->
        receive do
          {:doc_match, keys} -> keys
        after
          0 -> :done
        end
      end)
      |> Enum.take_while(&(&1 != :done))
    end

    drain_doc.()
    opts = [file_system: {Files, files}, fast_scopes: true, spy: self()]
    result = Solid.render!(page, doc, opts)
    calls = drain_doc.()

    assert IO.iodata_to_binary(result) ==
             "L|hero.png|Home|1:hero.png:none|hero.png|A|hero.png|Home|0::none|O"

    assert calls == [["title"], ["title"]]

    # Spy Map matcher is never called on empty/missing local scopes or include frames
    drain_map = fn ->
      Stream.repeatedly(fn ->
        receive do
          {:match, map, keys} -> {map, keys}
        after
          0 -> :done
        end
      end)
      |> Enum.take_while(&(&1 != :done))
    end

    drain_map.()
    map_page = Solid.parse!("{% assign local = 'L' %}{% include 'p', arg: 'V' %}")
    map_files = %{"p" => "{{ local }}|{{ arg }}|{{ root }}"}
    map_data = %{"root" => "R"}

    assert IO.iodata_to_binary(
             Solid.render!(map_page, map_data,
               file_system: {Files, map_files},
               matcher_module: SpyMatcher,
               fast_scopes: true,
               spy: self()
             )
           ) == "L|V|R"

    map_calls = drain_map.()

    # Host matcher called only once per variable on root counter_vars (never on vars or include frame)
    assert map_calls == [{map_data, ["root"]}]

    # nil in include bindings shadows root data
    nil_page = Solid.parse!("{% include 'n', root: nil %}")
    nil_files = %{"n" => "{{ root }}"}

    assert IO.iodata_to_binary(
             Solid.render!(nil_page, %{"root" => "R"},
               file_system: {Files, nil_files},
               fast_scopes: true
             )
           ) == ""

    # Literal and dynamic parent: arguments are both omitted from include_bindings/1
    parent_tags = Map.put(Solid.Tag.default_tags(), "read_binding", BindingReader)
    parent_files = %{"p" => "{% read_binding %}"}
    parent_data = %{"v" => "val"}

    lit_parent = Solid.parse!("{% include 'p', parent: 'lit', src: 's' %}", tags: parent_tags)
    dyn_parent = Solid.parse!("{% include 'p', parent: v, src: 's' %}", tags: parent_tags)

    for fast? <- [false, true] do
      p_opts = [file_system: {Files, parent_files}, fast_scopes: fast?]

      assert IO.iodata_to_binary(Solid.render!(lit_parent, parent_data, p_opts)) == "1:s:none"
      assert IO.iodata_to_binary(Solid.render!(dyn_parent, parent_data, p_opts)) == "1:s:none"
    end
  end

  test "Solid.Bundle + Solid.CompiledFilters integrate with RenderPlan v3 end-to-end" do
    {:ok, bundle} =
      Solid.Bundle.build(
        %{
          "card.liquid" =>
            "{{ label | upcase }}|{{ label | badge }}|{{ label | wrap: '*' }}|{{ label | unknown_b }}",
          "rewritten" => "OLD"
        },
        transform: fn
          "rewritten", template ->
            %{template | parsed_template: [%Solid.Text{loc: nil, text: "NEW"}]}

          _name, template ->
            template
        end
      )

    page = Solid.parse!("{% include 'card', label: name %}::{% include 'rewritten' %}")
    data = %{"name" => "hi"}

    opts = [
      file_system: {Solid.Bundle, bundle},
      custom_filters: CompiledBundleFilters,
      prefix: "P",
      strict_filters: true
    ]

    assert Solid.render(page, data, opts) === Solid.render(%{page | plan: nil}, data, opts)

    assert {:error, [%Solid.UndefinedFilterError{filter: "unknown_b"}], mg_body} =
             Solid.render(page, data, opts)

    assert IO.iodata_to_binary(mg_body) == "P:HI|[hi]|*hi*|hi::NEW"

    assert Solid.render_with_errors(page, data, opts) ===
             Solid.render_with_errors(%{page | plan: nil}, data, opts)

    assert {:error, [%Solid.UndefinedFilterError{filter: "unknown_b"}], liq_body} =
             Solid.render_with_errors(page, data, opts)

    assert IO.iodata_to_binary(liq_body) == "P:HI|[hi]|*hi*|hi::NEW"

    # Direct Solid.Bundle tuple lookup skips Solid.FileSystem.read/3 completely
    :erlang.trace_pattern({Solid.FileSystem, :read, 3}, true, [])

    try do
      task =
        Task.async(fn ->
          receive do: (:start -> :ok)
          Solid.render(page, data, Keyword.delete(opts, :strict_filters))
        end)

      :erlang.trace(task.pid, true, [:call])
      send(task.pid, :start)
      assert {:ok, fast_body} = Task.await(task)
      assert IO.iodata_to_binary(fast_body) == "P:HI|[hi]|*hi*|hi::NEW"
      refute_receive {:trace, _, :call, {Solid.FileSystem, :read, _}}
    after
      :erlang.trace_pattern({Solid.FileSystem, :read, 3}, false, [])
    end

    # 5-tuple settings in Argument.resolve/3 never suppress strict_variables: true errors
    strict_page = Solid.parse!("{{ missing }}")
    strict_opts = [strict_variables: true, file_system: {Solid.Bundle, bundle}]

    assert Solid.render(strict_page, %{}, strict_opts) ===
             Solid.render(%{strict_page | plan: nil}, %{}, strict_opts)

    assert {:error, [%Solid.UndefinedVariableError{variable: ["missing"]}], [""]} =
             Solid.render(strict_page, %{}, strict_opts)
  end

  test "matching-grammar wrapped bundle with Solid.Parser.Base calls start/filter_config/filter_table once" do
    {:ok, bundle} =
      Solid.Bundle.build(
        %{
          "card.liquid" => "{{ label | badge }}:{{ ratio }}",
          "plain.liquid" => "OK"
        },
        parser: CustomBaseParser
      )

    page =
      Solid.parse!(
        "{% for i in (1..5) %}{% include 'card', label: i, ratio: 1.2 %}{% include 'plain' %}{% endfor %}",
        parser: CustomBaseParser
      )

    [%Solid.Tags.ForTag{body: body}] = page.plan

    assert [
             {:include, "card", %{"ratio" => 1.2}, [{"label", {:get, ["i"]}}], _},
             {:include, "plain", %{}, [], _}
           ] = body

    opts = [
      file_system: {WrappedBundleFS, bundle},
      parser: CustomBaseParser,
      custom_filters: CompiledBundleFilters
    ]

    # Exact parity for float literal include arg in MG and Liquid
    assert Solid.render(page, %{}, opts) === Solid.render(%{page | plan: nil}, %{}, opts)

    assert Solid.render_with_errors(page, %{}, opts) ===
             Solid.render_with_errors(%{page | plan: nil}, %{}, opts)

    :erlang.trace_pattern({Solid.RenderPlan, :start, 4}, true, [])
    :erlang.trace_pattern({Solid.RenderPlan, :filter_config, 1}, true, [:local])
    :erlang.trace_pattern({CompiledBundleFilters, :__solid_filter_table__, 0}, true, [])

    try do
      trace_task =
        Task.async(fn ->
          receive do: (:start -> :ok)
          Solid.render!(page, %{}, opts) |> IO.iodata_to_binary()
        end)

      :erlang.trace(trace_task.pid, true, [:call])
      send(trace_task.pid, :start)
      assert Task.await(trace_task) == "[1]:1.2OK[2]:1.2OK[3]:1.2OK[4]:1.2OK[5]:1.2OK"

      assert_receive {:trace, _, :call, {Solid.RenderPlan, :start, _}}
      refute_receive {:trace, _, :call, {Solid.RenderPlan, :start, _}}
      refute_receive {:trace, _, :call, {Solid.RenderPlan, :filter_config, _}}
      assert_receive {:trace, _, :call, {CompiledBundleFilters, :__solid_filter_table__, []}}
      refute_receive {:trace, _, :call, {CompiledBundleFilters, :__solid_filter_table__, []}}
    after
      :erlang.trace_pattern({Solid.RenderPlan, :start, 4}, false, [])
      :erlang.trace_pattern({Solid.RenderPlan, :filter_config, 1}, false, [:local])
      :erlang.trace_pattern({CompiledBundleFilters, :__solid_filter_table__, 0}, false, [])
    end
  end

  test "missing and unparseable include/render partials match plan: nil nested iolists exactly" do
    broken_files = %{"broken" => "{% if %}"}

    cases = [
      {~s({% include "missing", a: 0 %}), []},
      {~s({% render "missing", a: 0 %}), []},
      {~s({% include name, a: 0 %}), []},
      {~s({% include "broken", a: 0 %}), [file_system: {Files, broken_files}]},
      {~s({% render "broken", a: 0 %}), [file_system: {Files, broken_files}]}
    ]

    for {source, opts} <- cases do
      tpl = Solid.parse!(source)
      data = %{"name" => "missing"}
      assert Solid.render(tpl, data, opts) === Solid.render(%{tpl | plan: nil}, data, opts)

      assert Solid.render_with_errors(tpl, data, opts) ===
               Solid.render_with_errors(%{tpl | plan: nil}, data, opts)
    end
  end

  test "repeated read-only partial memo hit respects host lookup_mode (struct root and custom matcher)" do
    parts = %{"p5" => "{{ title }}{{ size }}{{ parent.title }}"}
    doc = %RootDoc{title: "shop", author: "Ada", size: 9}
    data = %{"title" => "T", "size" => 99}

    for source <- [
          ~s({% include "p5" %}{% include "p5" with nil %}),
          ~s({% include "p5" %}{% include "p5" %})
        ],
        {input, opts} <- [
          {doc, [file_system: {Files, parts}]},
          {data, [file_system: {Files, parts}, matcher_module: SpyMatcher]},
          {doc, [file_system: {Files, parts}, strict_filters: true]},
          {data, [file_system: {Files, parts}, matcher_module: SpyMatcher, strict_filters: true]}
        ] do
      tpl = Solid.parse!(source)
      assert Solid.render(tpl, input, opts) === Solid.render(%{tpl | plan: nil}, input, opts)

      assert Solid.render_with_errors(tpl, input, opts) ===
               Solid.render_with_errors(%{tpl | plan: nil}, input, opts)
    end
  end

  test "bundle fast path skips FileSystem.read and RenderPlan.prepared handles Template result" do
    raw = "Hi {{ x }}"
    tpl = Solid.parse!(raw)

    prepared = %Solid.FileSystem.Prepared{
      source: raw,
      parsed: {:ok, tpl},
      result: {:ok, tpl},
      parser: Solid.Parser,
      grammar: nil
    }

    assert {:ok, {:inline, _}} = Solid.RenderPlan.prepared(prepared)

    bundle = %{
      __struct__: Solid.Bundle,
      entries: %{"card" => prepared},
      by_index: {prepared},
      name_to_index: %{"card" => 0},
      grammar: nil,
      digest: "abc"
    }

    Process.put(:fs_spy, self())
    page = Solid.parse!("{% include 'card', x: 'ok' %}")

    assert IO.iodata_to_binary(Solid.render!(page, %{}, file_system: {Solid.Bundle, bundle})) ==
             "Hi ok"

    refute_received {:fs_read, _}
  after
    Process.delete(:fs_spy)
  end

  test "map paths preserve scope fallthrough, bracket references and virtual sizes" do
    data = %{
      "x" => %{"a" => "A", "flag" => true},
      "y" => %{"a" => nil, "flag" => false},
      "key" => "a",
      "s" => "go\r\n",
      "nested" => %{"size" => 17}
    }

    source = "{% assign x = y %}{{ x.a }}{{ x[key] }}{{ x.flag }}:{{ s.size }}:{{ nested.size }}"
    template = Solid.parse!(source)
    assert IO.iodata_to_binary(Solid.render!(template, data)) == "AAfalse:3:17"
    assert Solid.render(template, data) === Solid.render(%{template | plan: nil}, data)
  end

  test "loop bindings, nested exits, cases and missing branches retain their exact iolists" do
    sources = [
      "{% for x in xs %}{{x}}{% assign saved = x %}{% else %}{{ fallback }}{% endfor %}{{saved}}:{{forloop.index}}",
      "{% for x in xs %}{% if x == 2 %}{% continue %}{% endif %}{{ forloop.index }}{{ x }}{% endfor %}",
      "{% for x in (1..4) %}{{x}}{% if x == 2 %}B{% break %}{% endif %}y{% endfor %}{{ forloop.index }}",
      "{% for x in xs %}{% for y in (1..2) %}{{x}}:{{y}}{% endfor %}{{forloop.index}}{% endfor %}",
      "{% for x in xs %}{% capture v %}{{ x }}{% endcapture %}{% increment n %}{% cycle \"a\", \"b\" %}{{ v }}{% endfor %}",
      "{% case a %}{% when 1 %}A{% when 2 %}B{% else %}{{ a }}{% endcase %}",
      "{% unless a %}x{% elsif a == 1 %}one{% else %}other{% endunless %}",
      "{% if a %}{% endif %}{% comment %}hi{% endcomment %}{% raw %}{{a}}{% endraw %}"
    ]

    for source <- sources, xs <- [[], [1, 2, 3], [false, nil]], a <- [false, 1, 2, 3] do
      template = Solid.parse!(source)
      data = %{"a" => a, "xs" => xs, "fallback" => "empty"}
      assert Solid.render(template, data) === Solid.render(%{template | plan: nil}, data)
    end
  end

  test "an outer loop is visible again after a loop with no metadata reads" do
    template =
      Solid.parse!(
        "{% for x in (1..2) %}{% for y in (1..3) %}{{ y }}{% endfor %}/{{ forloop.index }};{% endfor %}"
      )

    assert template |> Solid.render!(%{}) |> IO.iodata_to_binary() == "123/1;123/2;"
  end

  test "runs of literal text retain single braces, trim boundaries and parser positions" do
    raw = Solid.parse!("{% raw %}☕ {{ x }} {% endraw %}")
    assert {:ok, [[~c"☕ {{ x }} "]]} = Solid.render(raw, %{})

    source = "A {b} {c}  \t\r\n {{- x -}} \n ☕"
    assert {:ok, [["A {b} {c}"], "1", ["☕"]]} = Solid.render(Solid.parse!(source), %{"x" => 1})

    assert {:error, "expected end of string", "{%- broken %}", %{}, {2, 2}, 4} =
             Solid.Parser.parse("A\n \t{%- broken %}")

    assert {:error, "expected end of string", "{% bad %}", %{}, {3, 6}, 6} =
             Solid.Parser.parse("☃{\n\n{% bad %}")
  end
end
