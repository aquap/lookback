defmodule Lookback.Events do
  @moduledoc false
  # events.log: the markers drawn on charts. A 6-byte header, "LKBE" and a
  # version :: u16, then append-only records of
  #   length :: u16 | term | crc32 :: u32
  # with term {at, kind, data}. Kinds are stored as integers, so reading the
  # file never creates an atom.

  @magic "LKBE"
  @version 1

  @kinds [boot: 1, deploy: 2, restart: 3, migration: 4, mark: 5, warning: 6]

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
  SHA-256 over the sorted `{module, md5}` of every module in `app`, the name
  and version of every loaded application, and the OTP release, so that a
  dependency or OTP upgrade changes it too. Only the host's own modules are
  hashed: reading a module's checksum loads it, which under `mix run` would
  load every dependency module.
  """
  def fingerprint(app) do
    modules = Application.spec(app, :modules) || []
    apps = for {name, _, vsn} <- Application.loaded_applications(), do: {name, vsn}

    {Enum.sort(Enum.map(modules, &{&1, md5(&1)})), Enum.sort(apps),
     :erlang.system_info(:otp_release)}
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp md5(module) do
    module.module_info(:md5)
  rescue
    UndefinedFunctionError -> nil
  end

  @doc """
  The events to append at boot, given the log so far. A boot is a release
  when the fingerprint or the host's `:release` value differs from the
  previous boot's, else a restart.
  """
  def boot_events(log, fingerprint, vsn, release, now, extra \\ %{}) do
    boot = {now, :boot, Map.merge(extra, %{fingerprint: fingerprint, release: release})}

    case log |> Enum.filter(&match?({_, :boot, _}, &1)) |> List.last() do
      nil ->
        [boot]

      {_, :boot, previous} ->
        if previous[:fingerprint] == fingerprint and previous[:release] == release,
          do: [boot, {now, :restart, %{}}],
          else: [
            boot,
            {now, :deploy,
             Map.merge(extra, %{fingerprint: fingerprint, vsn: vsn, release: release})}
          ]
    end
  end

  @doc "A marker's label: `release <vsn> <id>`, `migration <version>`, a mark's text."
  # A release is named by the host's :release value, else by its fingerprint.
  # A release's commit when known; a fingerprint stays in the detail, since it is not a commit.
  def label(:deploy, data),
    do: String.trim("release #{data[:vsn]} #{String.slice(data[:release] || "", 0, 7)}")

  def label(:restart, _data), do: "restart"
  def label(:migration, data), do: "migration #{data[:version]}"
  def label(:mark, data), do: data[:label]

  # The full release value (or the fingerprint's start) and the pool sizes.
  def detail(:deploy, data) do
    id =
      case data do
        %{release: r} when is_binary(r) -> r
        %{fingerprint: f} when is_binary(f) -> "fingerprint #{String.slice(f, 0, 12)}"
        _ -> nil
      end

    pools = for {repo, size} <- Map.get(data, :pool_sizes, %{}), do: "#{repo} pool #{size}"
    Enum.join(Enum.reject([id | pools], &is_nil/1), " · ")
  end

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
end
