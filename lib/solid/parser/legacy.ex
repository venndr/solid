defmodule Solid.Parser.Legacy do
  @moduledoc false
  use Solid.Parser.Base
  defparsec(:comment, Solid.Tag.Comment.spec(__MODULE__), doc: false)
  defparsec(:include, Solid.Tag.Include.spec(__MODULE__), doc: false)
  defparsec(:render, Solid.Tag.Render.spec(__MODULE__), doc: false)
end
