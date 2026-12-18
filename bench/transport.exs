# Per-call cost of the Forcola transport vs System.cmd.
# Run: mix run bench/transport.exs
{:ok, server} = Tmex.Server.start_link(mode: :owned)
info = Tmex.Server.info(server)
env = Tmex.Env.minimal()
n = 100
fmt = "\#{pid}"

{:ok, argv} = Tmex.Transport.Cmd.build(info, [["display-message", "-p", fmt]], [])
[bin | args] = argv

time = fn label, f ->
  for _ <- 1..10, do: f.()
  {us, _} = :timer.tc(fn -> for _ <- 1..n, do: f.() end)
  IO.puts(:io_lib.format("~-40s ~6.2f ms/call", [label, us / n / 1000]))
end

time.("System.cmd", fn -> {_, 0} = System.cmd(bin, args, env: env) end)

time.("Forcola.run (legacy env)", fn ->
  {:ok, %{status: 0}} = Forcola.run(argv, timeout_ms: 5_000, env: env)
end)

time.("Forcola.run (env_mode: :replace)", fn ->
  {:ok, %{status: 0}} = Forcola.run(argv, timeout_ms: 5_000, env_mode: :replace, env: env)
end)

time.("Tmex.Transport.Cmd.run", fn ->
  {:ok, _} = Tmex.Transport.Cmd.run(info, [["display-message", "-p", fmt]])
end)

Tmex.Server.stop(server)
