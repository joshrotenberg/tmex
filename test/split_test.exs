defmodule Tmex.SplitTest do
  use Tmex.Case, async: true

  alias Tmex.{Guard, PaneState}
  alias Tmex.Transport.Cmd

  test "a background job preserves focus and retains output and its exit", %{server: s, tmp: tmp} do
    {:ok, anchor} = Tmex.spawn(s, ["sleep", "30"])
    log = Path.join(tmp, "job's output.log")

    argv = [
      "sh",
      "-c",
      "printf 'pid=%s dir=%s flag=%s\\n' \"$$\" \"${PWD##*/}\" \"$FLAG\"; printf '%s\\n' \"$1\"; exit 7",
      "job",
      "literal $HOME\nlast line;"
    ]

    assert {:ok, job} =
             Tmex.split(anchor, argv,
               direction: :below,
               percent: 30,
               cwd: tmp,
               env: %{"FLAG" => "two words"},
               log: log
             )

    assert job.session == anchor.session
    assert job.server == anchor.server
    assert job.id != anchor.id
    assert {:ok, [^anchor, ^job]} = Tmex.panes(s)
    assert {:ok, %PaneState{dead?: true, status: 7}} = Tmex.Wait.dead(job)
    assert {:ok, screen} = Tmex.capture(job)

    first = "pid=#{job.pid} dir=#{Path.basename(tmp)} flag=two words"
    assert Enum.take(screen.rows, 3) == [first, "literal $HOME", "last line;"]
    expected = Enum.join([first, "literal $HOME", "last line;", ""], "\r\n")
    assert await_bytes(log, expected) == expected

    assert {:ok, active} =
             Cmd.run(anchor, [
               ["list-panes", "-t", anchor.id, "-F", "\#{pane_id}:\#{pane_active}"]
             ])

    assert String.split(active, "\n", trim: true) == ["#{anchor.id}:1", "#{job.id}:0"]
    assert {:ok, original_screen} = Tmex.capture(anchor)
    assert elem(screen.size, 1) < elem(original_screen.size, 1)
  end

  test "invalid options and stale anchors cannot change the layout", %{server: s} do
    {:ok, pane} = Tmex.spawn(s, ["sleep", "30"])

    assert {:error, :not_sent, {:invalid, {:direction, :middle}}} =
             Tmex.split(pane, ["true"], direction: :middle)

    assert {:error, :not_sent, {:invalid, {:percent, 100}}} =
             Tmex.split(pane, ["true"], percent: 100)

    assert {:error, :not_sent, {:invalid, {:too_long, _}}} =
             Tmex.split(pane, ["printf", String.duplicate("x", 16_000)])

    assert {:error, :not_sent, :pid_changed} =
             Tmex.split(%{pane | pid: pane.pid + 1}, ["true"])

    assert {:error, :not_sent, :server_changed} =
             Tmex.split(%{pane | server: {"1", "2"}}, ["true"])

    assert pane_ids(pane) == [pane.id]
  end

  test "a window with no room for a split keeps its original pane", %{server: s} do
    {:ok, pane} = Tmex.spawn(s, ["sleep", "30"], size: {20, 2})
    assert {:error, :failed, _} = Tmex.split(pane, ["true"], direction: :below)
    assert pane_ids(pane) == [pane.id]
  end

  test "a failed setup removes the placeholder and leaves the anchor", %{server: s, tmp: tmp} do
    {:ok, pane} = Tmex.spawn(s, ["sleep", "30"])

    intercepted =
      intercept_launch(pane, tmp, "printf 'ok\\n'; printf 'setup failed\\n' >&2; exit 1")

    assert {:error, :failed, {:tmux, 1, "setup failed"}} = Tmex.split(intercepted, ["true"])
    assert pane_ids(pane) == [pane.id]
  end

  test "a launch timeout is indeterminate and leaves the pane for inspection", %{
    server: s,
    tmp: tmp
  } do
    {:ok, pane} = Tmex.spawn(s, ["sleep", "30"])
    intercepted = intercept_launch(pane, tmp, "exec sleep 30")

    assert {:error, :indeterminate, :timeout} =
             Tmex.split(intercepted, ["true"], timeout_ms: 500)

    assert [id, new_id] = pane_ids(pane)
    assert id == pane.id and new_id != pane.id
  end

  test "a changed placeholder prevents every command after the guard", %{server: s} do
    {:ok, pane} = Tmex.spawn(s, ["sleep", "30"])
    stale = %{pane | pid: pane.pid + 1}

    assert {:error, :not_sent, :pid_changed} =
             Guard.run_pending(stale, [["kill-pane", "-t", pane.id]], 5_000)

    assert pane_ids(pane) == [pane.id]
  end

  defp pane_ids(pane) do
    {:ok, output} = Cmd.run(pane, [["list-panes", "-t", pane.id, "-F", "\#{pane_id}"]])
    String.split(output, "\n", trim: true)
  end

  defp intercept_launch(pane, tmp, action) do
    File.ln_s!(pane.tmux, Path.join(tmp, "actual-tmux"))
    wrapper = Path.join(tmp, "tmux-wrapper")

    File.write!(wrapper, """
    #!/bin/sh
    for arg in "$@"; do
      if [ "$arg" = respawn-pane ]; then
        #{action}
      fi
    done
    exec "$(dirname "$0")/actual-tmux" "$@"
    """)

    File.chmod!(wrapper, 0o700)
    %{pane | tmux: wrapper}
  end
end
