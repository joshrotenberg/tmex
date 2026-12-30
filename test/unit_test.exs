defmodule Tmex.UnitTest do
  use ExUnit.Case, async: true

  alias Tmex.{Error, Format, Transport.Cmd}

  describe "Error.classify/2" do
    test "known messages" do
      assert Error.classify("no server running on /tmp/x/server\n", 1) == :no_server

      assert Error.classify("error connecting to /tmp/x (No such file or directory)\n", 1) ==
               :no_server

      assert Error.classify("error connecting to /tmp/x (Connection refused)\n", 1) == :no_server
      assert Error.classify("can't find pane: %9\n", 1) == :not_found
      assert Error.classify("can't find session: =a\n", 1) == :not_found
      assert Error.classify("duplicate session: a\n", 1) == :duplicate
      assert Error.classify("server exited unexpectedly\n", 1) == :unreachable
      assert Error.classify("no current target\n", 1) == :no_target
    end

    test "both ends anchored" do
      assert {:tmux, 1, _} = Error.classify("oops: can't find pane: %9", 1)
      assert {:tmux, 1, _} = Error.classify("server exited unexpectedly, sort of", 1)
      assert {:tmux, 1, _} = Error.classify("error connecting to /x (Permission denied)", 1)
    end
  end

  describe "Format" do
    test "round trip with awkward values" do
      f = Format.new(~w(pane_id session_name))
      out = "%1#{f.sep}a b\tc#{f.term}\n%2#{f.sep}#{f.term}\n"

      assert {:ok, [%{"pane_id" => "%1", "session_name" => "a b\tc"}, %{"pane_id" => "%2"}]} =
               Format.parse(f, out)
    end

    test "short or truncated output is an error" do
      f = Format.new(~w(pane_id session_name))
      assert {:error, {:malformed, _}} = Format.parse(f, "%1#{f.sep}a#{f.term}\n%2#{f.sep}b")
      assert {:error, {:malformed, _}} = Format.parse(f, "%1#{f.term}\n")
      assert {:ok, []} = Format.parse(f, "")
    end

    test "markers differ per request" do
      refute Format.new(["pane_id"]).sep == Format.new(["pane_id"]).sep
    end
  end

  describe "Transport.Cmd.build/3" do
    @conn %{tmux: "/usr/bin/tmux", socket: "/tmp/s"}

    test "adds -u -S -f -N and joins commands" do
      assert {:ok, argv} = Cmd.build(@conn, [~w(a b), ~w(c)], [])
      assert argv == ~w(/usr/bin/tmux -u -S /tmp/s -f /dev/null -N a b ; c)
    end

    test "escapes a trailing semicolon" do
      assert {:ok, argv} = Cmd.build(@conn, [["send", "x;"]], [])
      assert List.last(argv) == "x\\;"
    end

    test "rejects NUL and oversized command lines" do
      assert {:error, {:invalid, _}} = Cmd.build(@conn, [["a\0b"]], [])

      assert {:error, {:invalid, {:too_long, _}}} =
               Cmd.build(@conn, [[String.duplicate("x", 20_000)]], [])
    end
  end

  test "sanitize" do
    assert Tmex.sanitize("a\r\nb\rc\td") == {:ok, "a\nb\nc\td"}
    assert Tmex.sanitize("a\e[31m") == {:error, {:control_byte, 27}}
    assert Tmex.sanitize("a\x7f") == {:error, {:control_byte, 127}}
    assert Tmex.sanitize("ünï ✓") == {:ok, "ünï ✓"}
  end

  test "key names are a closed set" do
    assert Tmex.key_names([:enter, {:ctrl, ?c}, {:f, 5}, :page_up]) ==
             {:ok, ["Enter", "C-c", "F5", "PPage"]}

    assert {:error, {:key, "Enter"}} = Tmex.key_names(["Enter"])
    assert {:error, {:key, {:ctrl, ?C}}} = Tmex.key_names([{:ctrl, ?C}])
    assert {:error, _} = Tmex.key_names([])
  end

  test "pane ids" do
    assert Tmex.Pane.valid_id?("%0")
    assert Tmex.Pane.valid_id?("%12")
    refute Tmex.Pane.valid_id?("%01")
    refute Tmex.Pane.valid_id?("0")
    refute Tmex.Pane.valid_id?("%1;")
  end

  test "socket length" do
    assert :ok = Tmex.Server.check_socket_length("/tmp/s")

    assert {:error, {:socket_path_too_long, _}} =
             Tmex.Server.check_socket_length("/" <> String.duplicate("x", 120))
  end
end
