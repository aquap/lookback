defmodule Lookback.Store.File do
  @moduledoc false
  # One preallocated file per series: a header, then one ring of rows per tier.
  # The slot for bucket t is rem(div(t, step), length), so writes never read
  # and there is no index or write pointer.

  alias Lookback.{Header, Row}

  def path(dir, id), do: Path.join([dir, "series", id <> ".lkb"])

  def create(dir, %Header{} = header) do
    path = path(dir, header.id)

    with :ok <- mkdir(Path.dirname(path)),
         {:ok, fd} <- :file.open(path, [:write, :raw, :binary]) do
      try do
        with :ok <- :file.pwrite(fd, 0, Header.encode(header)),
             :ok <- allocate(fd, Header.file_size(header)),
             do: File.chmod(path, 0o600)
      after
        :file.close(fd)
      end
    end
  end

  defp mkdir(dir) do
    with :ok <- File.mkdir_p(dir), do: File.chmod(dir, 0o700)
  end

  defp allocate(fd, size) do
    case :file.allocate(fd, 0, size) do
      :ok -> :ok
      {:error, _} -> :file.pwrite(fd, size - 1, <<0>>)
    end
  end

  @doc """
  Deletes series files not written for longer than `retention.(id)` seconds,
  so every row in them is past retention, and returns their ids. Works from
  the directory listing, so a file whose header cannot be read, such as one
  from a newer format version, expires as well.
  """
  def age_out(dir, now, retention) do
    dir = Path.join(dir, "series")

    for file <- ls(dir),
        Path.extname(file) == ".lkb",
        id = Path.rootname(file),
        path = Path.join(dir, file),
        now - mtime(path) > retention.(id) do
      File.rm(path)
      id
    end
  end

  defp ls(dir) do
    case File.ls(dir) do
      {:ok, files} -> files
      {:error, _} -> []
    end
  end

  @doc false
  def mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: t}} -> t
      {:error, _} -> 0
    end
  end

  @doc "Reads every header under `dir`: a list of `{:ok, header}` or `{:error, id, reason}`."
  def headers(dir) do
    case File.ls(Path.join(dir, "series")) do
      {:ok, files} ->
        # Files set aside for copying (<id>.v<version>.lkb) are not series of their own.
        for file <- files,
            Path.extname(file) == ".lkb",
            not String.contains?(Path.rootname(file), "."),
            do: read_header(dir, Path.rootname(file))

      {:error, _} ->
        []
    end
  end

  defp read_header(dir, id) do
    with {:ok, fd} <- :file.open(path(dir, id), [:read, :raw, :binary]),
         {:ok, bin} <- read_and_close(fd, 0, Header.size()),
         {:ok, header} <- Header.decode(id, bin) do
      {:ok, header}
    else
      {:error, reason} -> {:error, id, reason}
      :eof -> {:error, id, :corrupt}
    end
  end

  defp read_and_close(fd, offset, size) do
    :file.pread(fd, offset, size)
  after
    :file.close(fd)
  end

  @doc """
  Writes rows given as `{header, step, t, row}`, one `pwrite` per file.
  A row's `:coverage` is the number of 1-minute buckets merged into it.
  """
  def put(dir, rows) do
    rows
    |> Enum.group_by(fn {header, _, _, _} -> header end, fn {header, step, t, row} ->
      locate(header, step, t, row)
    end)
    |> Enum.reduce_while(:ok, fn {header, writes}, :ok ->
      case write(path(dir, header.id), writes) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp locate(header, step, t, row) do
    tier = tier!(header, step)
    coverage = Map.get(row, :coverage, div(step, 60))
    {offset(tier, t), Row.encode(header.fields, t, row, coverage)}
  end

  defp write(path, writes) do
    with {:ok, fd} <- :file.open(path, [:read, :write, :raw, :binary]) do
      try do
        case :file.pwrite(fd, writes) do
          :ok -> :ok
          {:error, {_n, reason}} -> {:error, reason}
        end
      after
        :file.close(fd)
      end
    end
  end

  @doc "Rows of tier `step` for buckets in `[from, to)`, as `{t, row | nil}`."
  def range(dir, header, step, from, to) do
    tier = tier!(header, step)
    from = Lookback.Header.start(header, step, from)
    to = max(from, Lookback.Header.start(header, step, to + step - 1))
    # The ring holds at most `length` slots: the newest ones of the range.
    from = max(from, to - tier.length * step)
    n = div(to - from, step)
    first = slot(tier, from)

    chunks =
      if first + n <= tier.length,
        do: [{first, n}],
        else: [{first, tier.length - first}, {0, first + n - tier.length}]

    case :file.open(path(dir, header.id), [:read, :raw, :binary]) do
      {:ok, fd} ->
        try do
          chunks
          |> Enum.map(fn {slot, count} -> pread(fd, tier, slot, count) end)
          |> IO.iodata_to_binary()
          |> decode(header, tier.row_size, from, step)
        after
          :file.close(fd)
        end

      {:error, _} ->
        for t <- from..(to - step)//step, from < to, do: {t, nil}
    end
  end

  defp pread(fd, tier, slot, count) do
    size = count * tier.row_size

    case :file.pread(fd, tier.offset + slot * tier.row_size, size) do
      {:ok, bin} when byte_size(bin) == size -> bin
      _ -> <<0::size(size * 8)>>
    end
  end

  defp decode(bin, header, row_size, from, step) do
    rows = for <<row::binary-size(^row_size) <- bin>>, do: row

    for {row, i} <- Enum.with_index(rows) do
      t = from + i * step
      {t, Row.decode(header.kind, header.fields, row, t)}
    end
  end

  defp tier!(header, step),
    do:
      Enum.find(header.tiers, &(&1.step == step)) ||
        raise(ArgumentError, "no tier with step #{step}")

  defp slot(tier, t), do: rem(div(t, tier.step), tier.length)
  defp offset(tier, t), do: tier.offset + slot(tier, t) * tier.row_size
end
