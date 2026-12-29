defmodule Lookback.Events do
  @moduledoc false
  # events.log: the markers drawn on charts. A 6-byte header, "LKBE" and a
  # version :: u16, then append-only records of
  #   length :: u16 | term | crc32 :: u32
  # with term {at, kind, data}. Kinds are stored as integers, so reading the
  # file never creates an atom.

  @magic "LKBE"
  @version 1

  @kinds [boot: 1, deploy: 2, restart: 3, migration: 4, mark: 5, warning: 6, deps: 7, otp: 8]

  def path(dir), do: Path.join(dir, "events.log")

  def append(dir, events) do
    iodata = Enum.map(events, &record/1)

    File.write(path(dir), iodata, [:append, :binary])
  end

  defp record(event) do
    bin = encode(event)
    <<byte_size(bin)::little-16, bin::binary, :erlang.crc32(bin)::little-32>>
  end

  defp encode({at, kind, data}), do: :erlang.term_to_binary({at, @kinds[kind], data})

  @doc "Whether an event's record fits the 16-bit length; a longer one would hide every record after it."
  def fits?(event), do: byte_size(encode(event)) <= 0xFFFF

  @doc """
  Reads the log, creating it with its header when absent. Returns `{:ok,
  events, skipped}`, where `skipped` counts intact records that could not be
  decoded, or `{:error, {:unknown_version, v}}` for a log written by another
  format version, which is left untouched. A log without the header predates
  versioning and is started afresh.
  """
  def open(dir, converters \\ %{}) do
    path = path(dir)

    case File.read(path) do
      {:ok, <<@magic, @version::little-16, records::binary>>} ->
        {events, skipped, tail} = decode(records, [], 0)
        # A torn or corrupt tail is cut off, so later appends stay readable.
        if tail != <<>>,
          do: truncate(path, byte_size(@magic) + 2 + byte_size(records) - byte_size(tail))

        {:ok, events, skipped}

      {:ok, <<@magic, version::little-16, records::binary>>} ->
        case converters[version] do
          conv when version < @version and conv != nil -> convert(path, conv.events(records))
          _ -> {:error, {:unknown_version, version}}
        end

      _absent_or_unversioned ->
        with :ok <- File.write(path, <<@magic, @version::little-16>>),
             :ok <- File.chmod(path, 0o600),
             do: {:ok, [], 0}
    end
  end

  # An older log, converted to the current format through a temporary file,
  # fsync and rename, so a crash leaves either the old log or the new one.
  defp convert(path, events) do
    tmp = path <> ".tmp"
    bin = IO.iodata_to_binary([<<@magic, @version::little-16>> | Enum.map(events, &record/1)])

    with :ok <- File.write(tmp, bin),
         :ok <- File.chmod(tmp, 0o600),
         {:ok, fd} <- :file.open(tmp, [:read, :raw]),
         :ok <-
           (try do
              :file.sync(fd)
            after
              :file.close(fd)
            end),
         :ok <- File.rename(tmp, path),
         do: {:ok, events, 0}
  end

  @doc "Reads the log's events without creating or changing it; `[]` when unreadable."
  def read(dir) do
    case File.read(path(dir)) do
      {:ok, <<@magic, @version::little-16, records::binary>>} -> elem(decode(records, [], 0), 0)
      _ -> []
    end
  end

  # Decodes records, stopping at a torn or corrupt tail. A record that is
  # intact but cannot be decoded, such as one naming an atom the running code
  # does not have, is skipped.
  defp decode(<<n::little-16, bin::binary-size(n), crc::little-32, rest::binary>>, acc, skipped) do
    with {:crc, true} <- {:crc, :erlang.crc32(bin) == crc},
         {at, kind, data} when is_integer(at) and is_map(data) <- safe(bin),
         {kind, _} <- List.keyfind(@kinds, kind, 1) do
      decode(rest, [{at, kind, data} | acc], skipped)
    else
      {:crc, false} ->
        {Enum.reverse(acc), skipped, <<n::little-16, bin::binary, crc::little-32, rest::binary>>}

      _ ->
        decode(rest, acc, skipped + 1)
    end
  end

  defp decode(tail, acc, skipped), do: {Enum.reverse(acc), skipped, tail}

  defp truncate(path, size) do
    with {:ok, fd} <- :file.open(path, [:read, :write, :raw, :binary]) do
      :file.position(fd, size)
      :file.truncate(fd)
      :file.close(fd)
    end
  end

  defp safe(bin) do
    :erlang.binary_to_term(bin, [:safe])
  rescue
    ArgumentError -> nil
  end

  @doc """
  What a boot is compared on: `fingerprint`, a SHA-256 over the sorted `{module,
  md5}` of the host's own modules; `apps`, the sorted name and version of every
  other loaded application; and the OTP release and erts version. The checksum of
  a module that isn't loaded is read from its file, because `module_info(:md5)`
  would load the module and keep it in memory. Names are strings, so a later boot
  without that application can still read the record.
  """
  def parts(app) do
    modules = Application.spec(app, :modules) || []

    fingerprint =
      Enum.sort(Enum.map(modules, &{&1, md5(&1)}))
      |> :erlang.term_to_binary()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    apps =
      for {name, _, vsn} <- Application.loaded_applications(),
          name != app,
          do: {"#{name}", "#{vsn}"}

    %{
      fingerprint: fingerprint,
      apps: Enum.sort(apps),
      otp: "#{:erlang.system_info(:otp_release)}",
      erts: "#{:erlang.system_info(:version)}"
    }
  end

  defp md5(module) do
    with false <- :code.is_loaded(module),
         path when is_list(path) <- :code.which(module),
         {:ok, {_module, md5}} <- :beam_lib.md5(path) do
      md5
    else
      {:file, _} -> module.module_info(:md5)
      _ -> nil
    end
  end

  @doc """
  The events to append at boot, given the log so far: the boot, and one of a
  release, an OTP update, a dependency update or a restart. A release is a new
  `:release` value or app version, or changed code with the same applications
  and OTP: a dependency's macros and a new OTP compiler change the host's
  module checksums too, so changed code alongside them is put down to them. A
  previous boot recorded before the parts were kept separately is compared on
  `:release` alone; anything else counts as a dependency update, since
  Lookback itself changed.
  """
  def boot_events(log, parts, vsn, release, now, extra \\ %{}) do
    current = Map.merge(parts, %{vsn: vsn, release: release})
    boot = {now, :boot, Map.merge(extra, current)}

    case log |> Enum.filter(&match?({_, :boot, _}, &1)) |> List.last() do
      nil -> [boot]
      {_, :boot, previous} -> [boot, change(previous, current, extra, now)]
    end
  end

  defp change(%{apps: _} = previous, current, extra, now) do
    changes = changes(previous.apps, current.apps)
    otp? = {previous[:otp], previous[:erts]} != {current.otp, current.erts}

    release? =
      previous[:release] != current.release or previous[:vsn] != current.vsn or
        (previous[:fingerprint] != current.fingerprint and changes == [] and not otp?)

    cond do
      release? ->
        {now, :deploy, Map.merge(extra, release_data(current, changes))}

      otp? ->
        {now, :otp,
         %{otp: current.otp, erts: current.erts, from: previous[:erts], changes: changes}}

      changes != [] ->
        {now, :deps, %{changes: changes}}

      true ->
        {now, :restart, %{}}
    end
  end

  defp change(previous, current, extra, now) do
    if previous[:release] != current.release,
      do: {now, :deploy, Map.merge(extra, release_data(current, nil))},
      else: {now, :deps, %{changes: nil}}
  end

  defp release_data(current, changes),
    do: %{
      fingerprint: current.fingerprint,
      vsn: current.vsn,
      release: current.release,
      changes: changes
    }

  # {name, from, to}, with nil for an application added or removed.
  defp changes(before, now) do
    before = Map.new(before)
    now = Map.new(now)

    for name <- Enum.sort(Enum.uniq(Map.keys(before) ++ Map.keys(now))),
        before[name] != now[name],
        do: {name, before[name], now[name]}
  end

  @doc "A marker's label: `release <vsn> <id>`, `deps <names>`, `OTP <release>`, `migration <version>`, a mark's text."
  # A release is named by the host's :release value, else by its fingerprint.
  # A release's commit when known; a fingerprint stays in the detail, since it is not a commit.
  def label(:deploy, data),
    do: String.trim("release #{data[:vsn]} #{String.slice(data[:release] || "", 0, 7)}")

  def label(:deps, %{changes: [_ | _] = changes}) do
    {first, rest} = Enum.split(changes, 2)
    more = if rest == [], do: "", else: " +#{length(rest)}"
    "deps #{Enum.map_join(first, ", ", &elem(&1, 0))}#{more}"
  end

  def label(:deps, _data), do: "deps"
  def label(:otp, data), do: "OTP #{data[:otp]}"
  def label(:restart, _data), do: "restart"
  def label(:migration, data), do: "migration #{data[:version]}"
  def label(:mark, data), do: data[:label]

  # The full release value (or the fingerprint's start), the changed
  # applications and the pool sizes.
  def detail(:deploy, data) do
    id =
      case data do
        %{release: r} when is_binary(r) -> r
        %{fingerprint: f} when is_binary(f) -> "fingerprint #{String.slice(f, 0, 12)}"
        _ -> nil
      end

    pools = for {repo, size} <- Map.get(data, :pool_sizes, %{}), do: "#{repo} pool #{size}"
    join([id, describe(data[:changes]) | pools])
  end

  def detail(:otp, data),
    do: join(["erts #{data[:from]} to #{data[:erts]}", describe(data[:changes])])

  def detail(:deps, %{changes: nil}),
    do: "the earlier boot did not record which applications changed"

  def detail(:deps, data), do: describe(data[:changes])

  # A mark's data as `key value` pairs, cut to 200 bytes like its label.
  def detail(:mark, data) do
    case Map.delete(data, :label) do
      empty when map_size(empty) == 0 ->
        nil

      rest ->
        rest
        |> Enum.sort()
        |> Enum.map_join(" · ", fn {k, v} ->
          "#{k} #{if is_binary(v), do: v, else: inspect(v)}"
        end)
        |> binary_slice(0, 200)
    end
  end

  def detail(_kind, _data), do: nil

  defp join(parts), do: parts |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(" · ")

  # At most five changes, then a count of the rest.
  defp describe(nil), do: nil

  defp describe(changes) do
    {shown, rest} = Enum.split(changes, 5)

    text =
      Enum.map_join(shown, ", ", fn
        {name, nil, to} -> "#{name} #{to} added"
        {name, from, nil} -> "#{name} #{from} removed"
        {name, from, to} -> "#{name} #{from} to #{to}"
      end)

    if rest == [], do: text, else: "#{text} and #{length(rest)} more"
  end
end
