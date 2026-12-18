defmodule Tmex.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [Tmex.Lock]
    Supervisor.start_link(children, strategy: :one_for_one, name: Tmex.Supervisor)
  end
end
