defmodule Lookback.SecurityTest do
  # Hostile input from telemetry metadata, the public API and the page's own events.
  use ExUnit.Case

  import ExUnit.CaptureLog
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Telemetry.Metrics

  alias Lookback.Flusher

  @endpoint TestApp.Endpoint
  @moduletag :tmp_dir
  # The series of minutes recorded, which every instance writes.
  @recorded Lookback.Series.id(Lookback.Series.recorded(), %{})

  defp series_files(dir) do
    dir
    |> Path.join("lookback/series/*.lkb")
    |> Path.wildcard()
    |> Enum.reject(&(Path.basename(&1, ".lkb") == @recorded))
  end

  defp start(dir, metrics, opts \\ []) do
    start_supervised!(
      {TestApp.Telemetry,
       [
         otp_app: :lookback,
         store: :file,
         host_metrics: false,
         path: dir,
         ticker: false,
         metrics: metrics
       ] ++ opts}
    )
  end

  defp flusher, do: Process.whereis(Flusher.name(Lookback))
  defp sync, do: :sys.get_state(Flusher.name(Lookback))

  defp event(metadata, measurements \\ %{duration: 1}) do
    :telemetry.execute([:test, :op], measurements, metadata)
    sync()
  end

  # Registers each tag value, then records one value in a closed minute.
  defp record(values) do
    minute = div(System.os_time(:second), 60) * 60
    Flusher.tick(Lookback, at: minute - 60)
    for _ <- 1..2, v <- values, do: event(%{t: v})
    Flusher.tick(Lookback, at: minute)
  end

  defp labels, do: Lookback.headers() |> Enum.map(& &1.tags) |> Enum.sort()

  defp handler_keys do
    Enum.count(:persistent_term.get(), &match?({{Lookback.Recorder, _, {_, _}}, _}, &1))
  end

  describe "paths, the page and the host" do
    test "a tag value never reaches a file path", %{tmp_dir: dir} do
      start(dir, [counter("test.op.count", tags: [:t])])

      for v <- ["../../../escape", "/etc/passwd", "a\0b", String.duplicate("../", 500)],
          do: event(%{t: v})

      files = Path.wildcard(Path.join(dir, "**"), match_dot: true) -- [Path.join(dir, "lookback")]
      assert length(files) == 7

      for file <- files do
        assert Path.relative_to(file, dir) =~
                 ~r"^lookback/(events\.log|series|series/[0-9a-f]{32}\.lkb)$"
      end

      assert File.stat!(Path.join(dir, "lookback")).mode == 0o40700
      assert File.stat!(Path.join(dir, "lookback/series")).mode == 0o40700

      for file <- Path.wildcard(Path.join(dir, "lookback/series/*")),
          do: assert(File.stat!(file).mode == 0o100600)
    end

    test "markup in a tag value never reaches the page HTML unescaped", %{tmp_dir: dir} do
      start(dir, [summary("test.op.duration", tags: [:t])])
      record(["<img src=x onerror=alert(1)>", "\"><script>alert(2)</script>"])

      {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?range=1h")
      assert_push_event view, "lookback:data", %{series: [_, _]}
      html = render(view)

      refute html =~ "<img src=x"
      refute html =~ "<script>alert(2)"
    end

    test "a zoom over any range reads at most one tier's rows", %{tmp_dir: dir} do
      start(dir, [summary("test.op.duration", tags: [:t])])
      record(["ok"])
      {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?range=1h")
      assert_push_event view, "lookback:data", _

      for {from, to} <- [{0, 10 ** 15}, {-(10 ** 30), 10 ** 30}, {10 ** 40, 10 ** 41}, {-5, 5}] do
        {us, _} = :timer.tc(fn -> render_hook(view, "lookback:zoom", %{from: from, to: to}) end)
        assert_push_event view, "lookback:data", %{series: [%{cols: %{mean: mean}}]}
        assert length(mean) <= 1_000
        assert us < 500_000
      end
    end

    test "a malformed page event ends that page's process only", %{tmp_dir: dir} do
      start(dir, [summary("test.op.duration", tags: [:t])])
      record(["ok"])
      pid = flusher()
      Process.flag(:trap_exit, true)

      capture_log(fn ->
        for {name, params} <- [
              {"lookback:zoom", %{from: "a", to: %{}}},
              {"lookback:series", %{chart: "test-op-duration", labels: "x"}},
              {"lookback:nope", %{}}
            ] do
          {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?range=1h")
          assert_push_event view, "lookback:data", _
          catch_exit(render_hook(view, name, params))
        end
      end)

      assert flusher() == pid
      assert {:ok, _view, _html} = live(build_conn(), "/dashboard/lookback?range=1h")
    end

    test "when Lookback gives up, the host's supervisor carries on", %{tmp_dir: dir} do
      start(dir, [counter("test.op.count", tags: [:t])])
      host = Process.whereis(TestApp.Telemetry)
      ref = Process.monitor(Lookback)

      capture_log(fn ->
        for _ <- 1..4 do
          Process.exit(flusher(), :kill)
          Process.sleep(20)
        end

        assert_receive {:DOWN, ^ref, _, _, :shutdown}
      end)

      assert Process.whereis(TestApp.Telemetry) == host
      assert Supervisor.which_children(host) == []
      # A killed Flusher leaves its handlers attached; they must not raise.
      assert capture_log(fn -> :telemetry.execute([:test, :op], %{}, %{t: "new"}) end) == ""
    end
  end

  describe "series caps" do
    test "hold across restarts", %{tmp_dir: dir} do
      metrics = [counter("test.op.count", tags: [:user])]

      capture_log(fn ->
        for boot <- 1..4 do
          start(dir, metrics, max_series_per_metric: 3)
          for u <- 1..6, do: event(%{user: "#{boot}-#{u}"})
          stop_supervised!(TestApp.Telemetry)
        end
      end)

      assert length(series_files(dir)) == 4
      start(dir, metrics, max_series_per_metric: 3)
      # A value stored by an earlier boot keeps its series.
      event(%{user: "1-2"})

      assert %{"user" => "1-2"} in Enum.map(
               :sys.get_state(flusher()).series,
               &elem(&1, 1).header.tags
             )
    end

    test "a value with no event for 30 days frees its slot; its file is kept", %{tmp_dir: dir} do
      start(dir, [counter("test.op.count", tags: [:user])], max_series_per_metric: 1)
      minute = div(System.os_time(:second), 60) * 60
      Flusher.tick(Lookback, at: minute)
      event(%{user: "early"})
      event(%{user: "early"})
      Flusher.tick(Lookback, at: minute + 60)

      # The slot is held, so "late" is folded into other.
      capture_log(fn -> event(%{user: "late"}) end)
      assert labels() == [%{"user" => "early"}, %{"user" => "other"}]

      # 31 days on, the daily pass reopens folded keys and "late" takes the slot.
      Flusher.tick(Lookback, at: minute + 31 * 86_400)
      event(%{user: "late"})

      assert labels() == [%{"user" => "early"}, %{"user" => "late"}, %{"user" => "other"}]
      assert length(series_files(dir)) == 3
    end

    test "last seen survives a restart in the file's mtime", %{tmp_dir: dir} do
      metrics = [counter("test.op.count", tags: [:user])]
      start(dir, metrics, max_series_per_metric: 1)
      minute = div(System.os_time(:second), 60) * 60 - 40 * 86_400
      Flusher.tick(Lookback, at: minute)
      event(%{user: "old"})
      event(%{user: "old"})
      Flusher.tick(Lookback, at: minute + 60)
      stop_supervised!(TestApp.Telemetry)

      [file] = series_files(dir)
      assert File.stat!(file, time: :posix).mtime == minute

      # Last seen 40 days ago, so the slot is free after the restart.
      start(dir, metrics, max_series_per_metric: 1)
      event(%{user: "new"})
      assert labels() == [%{"user" => "new"}, %{"user" => "old"}]
    end

    test "a file unwritten for longer than its longest tier is deleted, readable or not",
         %{tmp_dir: dir} do
      start(dir, [counter("test.op.count", tags: [:user])])
      event(%{user: "gone"})
      stop_supervised!(TestApp.Telemetry)

      [file] = series_files(dir)
      <<"LKBK", 1::little-16, rest::binary>> = File.read!(file)
      newer = Path.join(Path.dirname(file), String.duplicate("a", 32) <> ".lkb")
      File.write!(newer, <<"LKBK", 2::little-16, rest::binary>>)
      now = System.os_time(:second)
      for f <- [file, newer], do: File.touch!(f, now - 401 * 86_400)

      start(dir, [counter("test.op.count", tags: [:user])])
      Flusher.tick(Lookback, at: div(now, 60) * 60)

      refute File.exists?(file)
      refute File.exists?(newer)
      assert Lookback.headers() == []
    end
  end

  describe "tag values" do
    test "route values outside the router share one handler key", %{tmp_dir: dir} do
      start(dir, [counter("test.op.count", tags: [:route])])
      conn = %{private: %{phoenix_router: TestApp.Router}}
      before = handler_keys()

      capture_log(fn ->
        for i <- 1..1_000,
            do: :telemetry.execute([:test, :op], %{}, %{route: "/p/#{i}", conn: conn})

        sync()
      end)

      assert [%{tags: %{"route" => "unmatched"}}] = Lookback.headers()
      assert handler_keys() - before == 1
    end

    test "a term that is not an atom, number or binary, or is a huge integer, is recorded as invalid",
         %{tmp_dir: dir} do
      start(dir, [counter("test.op.count", tags: [:t])])
      pid = flusher()
      before = handler_keys()
      for t <- [{:error, :timeout}, %{a: 1}, self(), [1, 2], 10 ** 5_000], do: event(%{t: t})

      assert flusher() == pid
      assert [%{tags: %{"t" => "invalid"}}] = Lookback.headers()
      assert handler_keys() - before == 1
    end

    test "a long value is cut to 200 bytes, and its variants share one key", %{tmp_dir: dir} do
      start(dir, [counter("test.op.count", tags: [:t])])
      pid = flusher()
      before = handler_keys()
      for i <- 1..100, do: event(%{t: String.duplicate("a", 5_000) <> "#{i}"})

      assert flusher() == pid
      assert [%{tags: %{"t" => t}}] = Lookback.headers()
      assert t == String.duplicate("a", 200)
      assert handler_keys() - before == 1
    end

    test "a value that is not UTF-8 reaches the page as valid text", %{tmp_dir: dir} do
      start(dir, [summary("test.op.duration", tags: [:t])])
      record([<<255, 254, 1>>, String.duplicate("é", 150)])
      {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?range=1h")
      assert_push_event view, "lookback:data", payload

      assert {:ok, _} = Jason.encode(payload)
      assert Enum.all?(payload.series, &(String.valid?(&1.label) and byte_size(&1.label) <= 202))
    end
  end

  describe "Lookback.mark/3" do
    test "data too large for a log record is dropped and later events stay readable",
         %{tmp_dir: dir} do
      start(dir, [counter("test.op.count")])
      Lookback.mark("before")

      log =
        capture_log(fn ->
          Lookback.mark("large", %{notes: String.duplicate("x", 70_000)})
          sync()
        end)

      Lookback.mark("after")
      sync()
      stop_supervised!(TestApp.Telemetry)
      start(dir, [counter("test.op.count")])
      sync()

      assert log =~ "data too large"

      assert [%{label: "before"}, %{label: "large"} = large, %{label: "after"}] =
               for({_, :mark, data} <- Lookback.events(0, :infinity), do: data)

      refute Map.has_key?(large, :notes)
    end

    test "a record naming an unknown atom is skipped with a warning, not the end of the log", %{
      tmp_dir: dir
    } do
      start(dir, [counter("test.op.count")])
      Lookback.mark("before")
      sync()
      # {1, 5, %{an_atom_nothing_defines: 1}} in the external term format.
      term =
        <<131, 104, 3, 97, 1, 97, 5, 116, 0::24, 1, 119, 23, "an_atom_nothing_defines", 97, 1>>

      record = <<byte_size(term)::little-16, term::binary, :erlang.crc32(term)::little-32>>
      File.write!(Lookback.Events.path(Lookback.config().dir), record, [:append])
      Lookback.mark("after")
      sync()
      stop_supervised!(TestApp.Telemetry)
      start(dir, [counter("test.op.count")])
      sync()

      assert ["before", "after"] =
               for({_, :mark, data} <- Lookback.events(0, :infinity), do: data.label)

      assert [%{code: :events_skipped, details: %{count: 1}}] = Lookback.warnings()
    end

    test "atoms in data are stored as strings, so the marker reads back at every boot",
         %{tmp_dir: dir} do
      start(dir, [counter("test.op.count")])

      Lookback.mark("deploy", %{
        env: :staging,
        ok: true,
        tags: [:a, {:b, nil}],
        at: ~D[2026-12-05]
      })

      sync()
      stop_supervised!(TestApp.Telemetry)
      start(dir, [counter("test.op.count")])
      sync()

      assert [
               %{
                 "env" => "staging",
                 "ok" => true,
                 "tags" => ["a", {"b", nil}],
                 "at" => ~D[2026-12-05]
               }
             ] =
               for({_, :mark, data} <- Lookback.events(0, :infinity), do: data)
    end

    test "arguments of the wrong type raise in the caller, not in the Flusher", %{tmp_dir: dir} do
      start(dir, [counter("test.op.count")])
      pid = flusher()
      assert_raise Protocol.UndefinedError, fn -> Lookback.mark({:not, :a, :string}) end
      assert_raise FunctionClauseError, fn -> apply(Lookback, :mark, ["label", :not_a_map]) end
      sync()
      assert flusher() == pid
    end
  end
end
