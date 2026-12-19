defmodule Lookback.Host do
  @moduledoc false
  # Host metrics from :os_mon, emitted every 10 s by a :telemetry_poller.

  import Telemetry.Metrics

  # :os_mon is the host's dependency, not Lookback's.
  @compile {:no_warn_undefined, [:cpu_sup, :memsup, :disksup]}

  # The 10-second poller, shared with connection pool sampling.
  def poller(name, measurements) do
    {:telemetry_poller,
     measurements: measurements, period: 10_000, name: Module.concat(name, Poller)}
  end

  def metrics do
    [
      # Named host.* so they sit on a "host" tab; the events stay under :lookback.
      last_value("host.cpu.utilisation", event_name: [:lookback, :host, :cpu], unit: :percent),
      # One metric tagged used or total, so both lines share a chart and its scale.
      last_value("host.memory",
        event_name: [:lookback, :host, :memory],
        measurement: :bytes,
        unit: :byte,
        tags: [:type]
      ),
      last_value("host.disk.free",
        event_name: [:lookback, :host, :disk],
        unit: :byte,
        tags: [:mount]
      )
    ]
  end

  def measure do
    :telemetry.execute([:lookback, :host, :cpu], %{utilisation: :cpu_sup.util()})

    memory = Map.new(:memsup.get_system_memory_data())
    total = memory[:total_memory] || memory[:system_total_memory]
    available = memory[:available_memory] || memory[:free_memory]

    if total && available do
      :telemetry.execute([:lookback, :host, :memory], %{bytes: total - available}, %{type: "used"})

      :telemetry.execute([:lookback, :host, :memory], %{bytes: total}, %{type: "total"})
    end

    for {mount, kbytes, used_percent} <- :disksup.get_disk_data(), kbytes > 0 do
      free = round(kbytes * 1024 * (100 - used_percent) / 100)
      :telemetry.execute([:lookback, :host, :disk], %{free: free}, %{mount: to_string(mount)})
    end

    :ok
  end
end
