defmodule FragmentedKeys.Error do
  @moduledoc """
  Error raised by the FK/2 profile (FK-SPEC 2.0, Section 14 and the TCK error codes).

  `:code` is one of `:bad_request`, `:unknown_ref`, `:invalid_input`, `:conflict`,
  `:backend_unavailable`, `:not_integer`, `:overflow`.
  """
  defexception [:code, :message]

  @type t :: %__MODULE__{code: atom(), message: String.t()}

  @doc false
  def raise!(code, message), do: raise(__MODULE__, code: code, message: message)
end
