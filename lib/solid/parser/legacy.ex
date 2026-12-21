defmodule Solid.Parser.Legacy do
  @moduledoc false
  use Solid.Parser.Base
  defparsec(:render, Solid.Tag.Render.spec(__MODULE__), doc: false)
end
