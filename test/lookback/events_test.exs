defmodule Lookback.EventsTest do
  use ExUnit.Case

  import ExUnit.CaptureLog

  alias Lookback.{Events, Flusher}

  @moduletag :tmp_dir

  defp start(dir, opts \\ []) do
    start_supervised!(
      {Lookback,
       [
         otp_app: :lookback,
         store: :file,
         host_metrics: false,
         path: dir,
         ticker: false,
         metrics: []
       ]
       |> Keyword.merge(opts)}
    )

    :sys.get_state(Flusher.name(Lookback))
  end

  defp kinds, do: Lookback.events(0, System.os_time(:second) + 1) |> Enum.map(&elem(&1, 1))

  test "the log is readable by its owner only", %{tmp_dir: dir} do
    assert {:ok, [], 0} = Events.open(dir)
    assert Bitwise.band(File.stat!(Events.path(dir)).mode, 0o777) == 0o600
  end

  test "boots are recorded as boot, then restart while the code is unchanged", %{tmp_dir: dir} do
    start(dir)
    assert kinds() == [:boot]
    stop_supervised!(Lookback)
    start(dir)
    assert kinds() == [:boot, :boot, :restart]
  end

  test "a boot recorded before parts were kept separately is followed by a deps update",
       %{tmp_dir: dir} do
    app_dir = Path.join(dir, "lookback")
    File.mkdir_p!(app_dir)
    {:ok, [], 0} = Events.open(app_dir)
    :ok = Events.append(app_dir, [{1, :boot, %{fingerprint: "old", release: nil}}])
    start(dir)

    assert [{_, :deps, %{changes: nil}}] =
             Enum.filter(Lookback.events(0, System.os_time(:second) + 1), &(elem(&1, 1) == :deps))
  end

  test "series files that cannot be read are reported; a newer version's is set aside", %{
    tmp_dir: dir
  } do
    series = Path.join([dir, "lookback", "series"])
    File.mkdir_p!(series)
    newer = Path.join(series, "a.lkb")
    File.write!(newer, <<"LKBK", 99::little-16, 0::size(4096 * 8)>>)
    File.write!(Path.join(series, "b.lkb"), "junk")

    capture_log(fn -> start(dir) end)

    assert [%{code: :series_skipped, details: details}] =
             Enum.filter(Lookback.warnings(), &(&1.code == :series_skipped))

    assert details == %{count: 2, reasons: %{unknown_version: 1, corrupt: 1}}
    refute File.exists?(newer)
    assert File.exists?(Path.join(series, "a.v99.lkb"))
  end

  test "a new :release value is a release even when the code is unchanged", %{tmp_dir: dir} do
    start(dir, release: "3f9e2c1d0b")
    stop_supervised!(Lookback)
    start(dir, release: "3f9e2c1d0b")
    stop_supervised!(Lookback)
    start(dir, release: "a1b2c3d4e5")

    assert [:boot, :boot, :restart, :boot, :deploy] == kinds()

    vsn = to_string(Application.spec(:lookback, :vsn))

    assert [{_, :deploy, %{release: "a1b2c3d4e5", vsn: ^vsn}}] =
             Enum.filter(
               Lookback.events(0, System.os_time(:second) + 1),
               &(elem(&1, 1) == :deploy)
             )
  end

  test "pool sizes of recorded repos are kept in the boot and release events", %{tmp_dir: dir} do
    metrics = Lookback.Metrics.pool([Lookback.PoolTest.SizedRepo])
    start(dir, release: "a", metrics: metrics)
    stop_supervised!(Lookback)
    start(dir, release: "b", metrics: metrics)

    assert [{_, :deploy, %{pool_sizes: %{"Lookback.PoolTest.SizedRepo" => 4}}}] =
             Enum.filter(
               Lookback.events(0, System.os_time(:second) + 1),
               &(elem(&1, 1) == :deploy)
             )
  end

  test "parts hash the host's modules as loaded ones report them, without loading any" do
    modules = Application.spec(:ecto_sql, :modules)
    unloaded = Enum.reject(modules, &:code.is_loaded/1)
    assert unloaded != []

    %{fingerprint: fingerprint} = Events.parts(:ecto_sql)
    assert Enum.reject(modules, &:code.is_loaded/1) == unloaded

    assert fingerprint ==
             modules
             |> Enum.map(&{&1, &1.module_info(:md5)})
             |> Enum.sort()
             |> :erlang.term_to_binary()
             |> then(&:crypto.hash(:sha256, &1))
             |> Base.encode16(case: :lower)
  end

  test "parts list other loaded applications by name, and the OTP release" do
    parts = Events.parts(:lookback)
    :ok = :application.load({:application, :fingerprint_dep, vsn: ~c"1.2.0", modules: []})

    try do
      after_load = Events.parts(:lookback)
      assert {"fingerprint_dep", "1.2.0"} in after_load.apps
      assert Map.delete(after_load, :apps) == Map.delete(parts, :apps)
    after
      Application.unload(:fingerprint_dep)
    end

    refute List.keymember?(parts.apps, "lookback", 0)
    assert parts.otp == "#{:erlang.system_info(:otp_release)}"
  end

  describe "a boot is classified by what changed since the previous one" do
    @parts %{
      fingerprint: "f1",
      apps: [{"phoenix", "1.8.16"}, {"plug", "1.18.0"}],
      otp: "28",
      erts: "16.4"
    }

    defp kind_after(changed, vsn \\ "1.0.0", release \\ nil) do
      log = Events.boot_events([], @parts, "1.0.0", nil, 1)

      [_boot, {_, kind, data}] =
        Events.boot_events(log, Map.merge(@parts, changed), vsn, release, 2)

      {kind, data}
    end

    test "nothing changed is a restart" do
      assert {:restart, _} = kind_after(%{})
    end

    test "changed code alone, a new version or a new :release value is a release" do
      assert {:deploy, %{changes: []}} = kind_after(%{fingerprint: "f2"})
      assert {:deploy, _} = kind_after(%{}, "1.1.0")
      assert {:deploy, %{release: "abc"}} = kind_after(%{}, "1.0.0", "abc")
    end

    test "a changed application version is a deps update, even when the code changed with it" do
      apps = [{"phoenix", "1.8.17"}, {"plug", "1.18.0"}, {"telemetry", "1.3.0"}]
      expected = [{"phoenix", "1.8.16", "1.8.17"}, {"telemetry", nil, "1.3.0"}]
      assert {:deps, %{changes: ^expected}} = kind_after(%{apps: apps})
      assert {:deps, %{changes: ^expected}} = kind_after(%{apps: apps, fingerprint: "f2"})
    end

    test "a changed OTP release or erts version is an OTP update, ahead of deps" do
      assert {:otp, %{otp: "28", erts: "16.5", from: "16.4"}} = kind_after(%{erts: "16.5"})

      assert {:otp, %{otp: "29", changes: [{"plug", "1.18.0", nil}]}} =
               kind_after(%{otp: "29", fingerprint: "f2", apps: [{"phoenix", "1.8.16"}]})
    end

    test "a release wins over deps and OTP, and keeps the changed applications" do
      assert {:deploy, %{changes: [{"phoenix", "1.8.16", "1.8.17"}]}} =
               kind_after(
                 %{otp: "29", apps: [{"phoenix", "1.8.17"}, {"plug", "1.18.0"}]},
                 "1.1.0"
               )
    end
  end

  test "deps and OTP updates are labelled by what changed" do
    changes = [
      {"ecto", "3.14.0", "3.15.0"},
      {"phoenix", "1.8.16", "1.8.17"},
      {"plug", nil, "1.18.0"}
    ]

    assert Events.label(:deps, %{changes: Enum.take(changes, 1)}) == "deps ecto"
    assert Events.label(:deps, %{changes: changes}) == "deps ecto, phoenix +1"

    assert Events.detail(:deps, %{changes: changes}) ==
             "ecto 3.14.0 to 3.15.0, phoenix 1.8.16 to 1.8.17, plug 1.18.0 added"

    assert Events.label(:deps, %{changes: nil}) == "deps"
    assert Events.label(:otp, %{otp: "28"}) == "OTP 28"

    assert Events.detail(:otp, %{
             erts: "16.5",
             from: "16.4",
             changes: [{"kernel", "10.4", "10.5"}]
           }) ==
             "erts 16.4 to 16.5 · kernel 10.4 to 10.5"
  end

  test "a release is labelled by its commit; a fingerprint is left to the detail" do
    assert Events.label(:deploy, %{vsn: "1.2.0", release: "abcdef123456"}) ==
             "release 1.2.0 abcdef1"

    assert Events.label(:deploy, %{vsn: "1.2.0", fingerprint: "844b69c4d54c99"}) ==
             "release 1.2.0"

    assert Events.detail(:deploy, %{fingerprint: "844b69c4d54c99"}) == "fingerprint 844b69c4d54c"
  end

  test "a mark's data is its detail" do
    assert Events.detail(:mark, %{:label => "flag on", "flag" => "new_checkout", "pct" => 10}) ==
             "flag new_checkout · pct 10"

    assert Events.detail(:mark, %{label: "load test"}) == nil
  end

  test "marks and warnings are appended", %{tmp_dir: dir} do
    start(dir)
    Lookback.mark(String.duplicate("x", 300), %{by: "ops"})
    capture_log(fn -> Flusher.tick(Lookback, at: 100) && Flusher.tick(Lookback, at: 40) end)

    assert [{_, :mark, %{:label => label, "by" => "ops"}}, {_, :warning, %{code: :clock_step}}] =
             Enum.reject(Lookback.events(0, System.os_time(:second) + 1), &(elem(&1, 1) == :boot))

    assert byte_size(label) == 200
  end

  test "a torn tail is ignored", %{tmp_dir: dir} do
    {:ok, [], 0} = Events.open(dir)
    :ok = Events.append(dir, [{1, :mark, %{label: "a"}}, {2, :mark, %{label: "b"}}])
    File.write!(Events.path(dir), <<9, 0, 1, 2>>, [:append])
    assert {:ok, [{1, :mark, _}, {2, :mark, _}], 0} = Events.open(dir)
  end

  test "a log from another format version is left untouched", %{tmp_dir: dir} do
    app_dir = Path.join(dir, "lookback")
    File.mkdir_p!(app_dir)
    newer = <<"LKBE", 2::little-16, "records this version cannot read">>
    File.write!(Events.path(app_dir), newer)

    log = capture_log(fn -> start(dir) && Lookback.mark("kept in memory") end)
    :sys.get_state(Flusher.name(Lookback))

    assert log =~ "unknown_version"
    assert File.read!(Events.path(app_dir)) == newer
    assert :mark in kinds()
  end

  test "a log without the header is started afresh", %{tmp_dir: dir} do
    app_dir = Path.join(dir, "lookback")
    File.mkdir_p!(app_dir)
    File.write!(Events.path(app_dir), <<97, 0, 131, 104, 3>>)
    start(dir)

    assert <<"LKBE", 1::little-16, _::binary>> = File.read!(Events.path(app_dir))
    assert kinds() == [:boot]
  end
end
