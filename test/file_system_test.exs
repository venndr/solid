defmodule Solid.FileSystemTest do
  use ExUnit.Case, async: true
  doctest Solid.FileSystem

  alias Solid.BlankFileSystem
  alias Solid.LocalFileSystem

  test "default file system" do
    assert_raise Solid.FileSystem.Error, fn ->
      BlankFileSystem.read_template_file("dummy", nil)
    end
  end

  test "local file system" do
    file_system = LocalFileSystem.new("/some/path")
    assert "/some/path/_mypartial.liquid" == LocalFileSystem.full_path("mypartial", file_system)

    assert "/some/path/dir/_mypartial.liquid" ==
             LocalFileSystem.full_path("dir/mypartial", file_system)

    assert_raise Solid.FileSystem.Error, fn ->
      LocalFileSystem.full_path("../dir/mypartial", file_system)
    end

    assert_raise Solid.FileSystem.Error, fn ->
      LocalFileSystem.full_path("/dir/../../dir/mypartial", file_system)
    end

    assert_raise Solid.FileSystem.Error, fn ->
      LocalFileSystem.full_path("/etc/passwd", file_system)
    end
  end

  test "naming the default parser or tags does not change the grammar" do
    for opts <- [[parser: Solid.Parser], [parser: nil], [tags: Solid.Tag.default_tags()]] do
      assert Solid.FileSystem.grammar(opts) == Solid.FileSystem.grammar([])
    end
  end

  def test_custom_template_filename_patterns do
    file_system = LocalFileSystem.new("/some/path", "%s.html")
    assert "/some/path/mypartial.html" == LocalFileSystem.full_path("mypartial", file_system)

    assert "/some/path/dir/mypartial.html" ==
             LocalFileSystem.full_path("dir/mypartial", file_system)
  end

  test "RenderPlan.prepared/1 unwraps default-grammar Template results and preserves custom ones" do
    tpl = Solid.parse!("Hi {{ name }}")

    default_prepared = %Solid.FileSystem.Prepared{
      source: "Hi {{ name }}",
      parsed: {:ok, tpl},
      result: {:ok, tpl},
      parser: Solid.Parser,
      grammar: nil
    }

    assert {:ok, {:inline, _}} = Solid.RenderPlan.prepared(default_prepared)

    custom_tags = Map.put(Solid.Tag.default_tags(), "current_line", CustomTags.CurrentLine)
    custom_tpl = Solid.parse!("{% current_line %}", tags: custom_tags)

    custom_prepared = %Solid.FileSystem.Prepared{
      source: "{% current_line %}",
      parsed: {:ok, custom_tpl},
      result: {:ok, custom_tpl},
      parser: Solid.Parser,
      grammar: Solid.FileSystem.grammar(tags: custom_tags)
    }

    assert {:ok, ^custom_tpl} = Solid.RenderPlan.prepared(custom_prepared)
  end
end
