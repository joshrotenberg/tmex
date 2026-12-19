# Per-call cost of a short-lived tmux client vs. the control-mode client.
# Run: mix run bench/control.exs
{:ok, server} = Tmex.Server.start_link(mode: :owned)
info = Tmex.Server.info(server)
{:ok, control} = Tmex.Control.start_link(server: server, notify: nil)
{:ok, pane} = Tmex.spawn(server, ["sleep", "600"])
n = 200
cmd = [["display-message", "-p", "\#{pid}"]]

time = fn label, f ->
  for _ <- 1..10, do: f.()
  {us, _} = :timer.tc(fn -> for _ <- 1..n, do: f.() end)
  IO.puts(:io_lib.format("~-40s ~6.2f ms/call", [label, us / n / 1000]))
end

time.("Cmd.run display-message", fn -> {:ok, _} = Tmex.Transport.Cmd.run(info, cmd) end)
time.("Control.run display-message", fn -> {:ok, _} = Tmex.Control.run(control, cmd) end)
time.("Tmex.capture (Cmd)", fn -> {:ok, _} = Tmex.capture(pane) end)
time.("Tmex.capture (control:)", fn -> {:ok, _} = Tmex.capture(pane, control: control) end)

Tmex.Control.stop(control)
Tmex.Server.stop(server)
