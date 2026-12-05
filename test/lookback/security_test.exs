defmodule Lookback.SecurityTest do
  # Hostile input from telemetry metadata, the public API and the page's own
  # events. Tests tagged :open_finding state the behaviour wanted for a finding
  # that is not fixed yet; they fail today and are excluded by default.
  # Run them with: mix test --only open_finding
  use ExUnit.Case

  import ExUnit.CaptureLog
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Telemetry.Metrics

  alias Lookback.Flusher

  @endpoint TestApp.Endpoint
  @moduletag :tmp_dir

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

  defp handler_keys do
    Enum.count(:persistent_term.get(), &match?({{Lookback.Recorder, _, {_, _}}, _}, &1))
  end

  describe "defences that hold" do
    test "a tag value never reaches a file path", %{tmp_dir: dir} do
      start(dir, [counter("test.op.count", tags: [:t])])

      for v <- ["../../../escape", "/etc/passwd", "a\0b", String.duplicate("../", 500)],
          do: event(%{t: v})

      files = Path.wildcard(Path.join(dir, "**"), match_dot: true) -- [Path.join(dir, "lookback")]
      assert length(files) == 6

      for file <- files do
        assert Path.relative_to(file, dir) =~
                 ~r"^lookback/(events\.log|series|series/[0-9a-f]{32}\.lkb)$"
      end

      assert File.stat!(Path.join(dir, "lookback")).mode == 0o40700
      assert File.stat!(Path.join(dir, "lookback/series")).mode == 0o40700

      for file <- Path.wildcard(Path.join(dir, "lookback/series/*")),
          do: assert(File.stat!(file).mode == 0o100600)
    end

    test "markup in a tag value is escaped in the page", %{tmp_dir: dir} do
      start(dir, [summary("test.op.duration", tags: [:t])])
      record(["<img src=x onerror=alert(1)>", "\"><script>alert(2)</script>"])

      {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?range=1h")
      assert_push_event view, "lookback:data", %{series: [_, _]}
      html = render(view)

      refute html =~ "<img src=x"
      refute html =~ "<script>alert(2)"
      assert html =~ "&lt;img src=x onerror=alert(1)&gt;"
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

  describe "open findings" do
    @describetag :open_finding

    test "1: the series caps hold across restarts", %{tmp_dir: dir} do
      metrics = [counter("test.op.count", tags: [:user])]

      capture_log(fn ->
        for boot <- 1..4 do
          start(dir, metrics, max_series_per_metric: 3)
          for u <- 1..6, do: event(%{user: "#{boot}-#{u}"})
          stop_supervised!(TestApp.Telemetry)
        end
      end)

      # Three series and "other"; today each boot adds three more files.
      assert length(Path.wildcard(Path.join(dir, "lookback/series/*.lkb"))) == 4
    end

    test "2: route values outside the router do not each keep a handler key", %{tmp_dir: dir} do
      start(dir, [counter("test.op.count", tags: [:route])])
      conn = %{private: %{phoenix_router: TestApp.Router}}
      before = handler_keys()

      capture_log(fn ->
        for i <- 1..1_000,
            do: :telemetry.execute([:test, :op], %{}, %{route: "/p/#{i}", conn: conn})

        sync()
      end)

      assert [%{tags: %{"route" => "unmatched"}}] = Lookback.headers()
      assert handler_keys() - before < 10
    end

    test "3a: a tag value that is not a string does not stop the Flusher", %{tmp_dir: dir} do
      start(dir, [counter("test.op.count", tags: [:t])])
      pid = flusher()
      capture_log(fn -> event(%{t: {:error, :timeout}}) end)
      assert flusher() == pid
    end

    test "3b: a tag value too long for the header does not stop the Flusher", %{tmp_dir: dir} do
      start(dir, [counter("test.op.count", tags: [:t])])
      pid = flusher()
      capture_log(fn -> event(%{t: String.duplicate("a", 5_000)}) end)
      assert flusher() == pid
    end

    test "3c: a tag value that is not UTF-8 does not break the page", %{tmp_dir: dir} do
      start(dir, [summary("test.op.duration", tags: [:t])])
      record([<<255, 254, 1>>])
      {:ok, view, _html} = live(build_conn(), "/dashboard/lookback?range=1h")
      assert_push_event view, "lookback:data", payload
      # The websocket serialiser raises on this payload and the page never loads.
      assert {:ok, _} = Jason.encode(payload)
    end

    test "4a: a mark with large data does not hide later events", %{tmp_dir: dir} do
      start(dir, [counter("test.op.count")])
      Lookback.mark("before")
      Lookback.mark("large", %{notes: String.duplicate("x", 70_000)})
      Lookback.mark("after")
      sync()
      stop_supervised!(TestApp.Telemetry)
      start(dir, [counter("test.op.count")])
      sync()

      labels = for {_, :mark, data} <- Lookback.events(0, :infinity), do: data.label
      assert "after" in labels
    end

    test "4b: a mark whose label is not a string does not stop the Flusher", %{tmp_dir: dir} do
      start(dir, [counter("test.op.count")])
      pid = flusher()
      capture_log(fn -> Lookback.mark({:not, :a, :string}) end)
      capture_log(fn -> Lookback.mark("label", :not_a_map) end)
      Process.sleep(50)
      assert flusher() == pid
    end
  end
end
