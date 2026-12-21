ExUnit.start()
ExUnit.configure(exclude: :skip, exclude: :integration)

defmodule Solid.TestMatchers do
  use Solid, delegates: false
end
