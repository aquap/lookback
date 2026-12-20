defmodule Lookback.Upgrade do
  @moduledoc false
  # In-place migration of series files written by another format version,
  # with another row layout, or with another tier schedule.
  #
  # At boot, plan/3 renames each such file from <id>.lkb to <id>.v<version>.lkb
  # and the Flusher creates a current <id>.lkb that records from the first
  # minute. copy/4 then moves one series' old rows into the new file, newest
  # first, writing only where the new file has no valid row (new rows win),
  # fsyncs the new file and deletes the old one. A crash mid-copy leaves the
  # old file, and the next boot copies it again.
  #
  # A converter for format version v is a module with:
  #   header(path) :: {:ok, attrs} | {:error, reason}
  #   rows(path, attrs, now) :: [{step, t, row}]
  #   up({attrs, rows}) :: {attrs, rows}   (to version v + 1)
  # where attrs has :name, :tags, :kind, :unit, :histogram, :created_at and
  # :definition_hash in the terms of version v + 1 after up/1. The current
  # version's reader is this module itself, for files whose layout differs.
  #
  # Supported upgrades (README, "Supported upgrade paths"): 1.x to 1.y and
  # 1.x to 2.y keep history; 1.x to 3.y does not. 0.x is not a major: 1.0 is
  # the last release that reads 0.x data. The mechanism here stays; the
  # version-specific steps (converters, Events converters, @renamed, the
  # summary carry-over) go once no supported path needs them: a step for data
  # written by 1.x is kept through 2.x and removed in 3.0, and every 0.x step
  # is removed after 1.0. Note beside each new step the release that added it.

  alias Lookback.{Header, Row, Series, Store}

  @aside ~r/^(?<id>[0-9a-f]+)\.v(?<version>\d+)\.lkb$/

  # Series whose metric was renamed: {old name, old tags} => {new name, new tags}.
  # Host memory: added in 0.9.4.
  @renamed %{
    {~w(host memory used), %{}} => {~w(host memory), %{"type" => "used"}},
    {~w(host memory total), %{}} => {~w(host memory), %{"type" => "total"}}
  }

  @doc """
  Sets aside, for copying, each file whose metric is no longer defined but
  whose history belongs to a current series, under that series' id, and
  creates the series' file:

    * a summary now a distribution with the same name, tag keys and unit:
      its count, sum, min and max carry over; its quantiles start empty
      (added in 0.9.4).
    * a distribution now with another `:range` or `:relative_error`: its
      rows carry over as they are, quantiles included (added in 0.9.5).
    * a series of a renamed metric (`@renamed`) now of the same kind and unit.
  """
  def carry_over(dir, metrics, tiers, offset \\ 0) do
    current = MapSet.new(metrics, &Series.definition_hash/1)

    retyped =
      for m <- metrics, Series.kind(m) == :distribution, into: %{} do
        {{Series.name(m), m.tags |> Enum.map(&to_string/1) |> Enum.sort(), to_string(m.unit)}, m}
      end

    defined =
      for m <- metrics, into: %{}, do: {{Series.name(m), Series.kind(m), to_string(m.unit)}, m}

    target = fn old ->
      case {old.kind, @renamed[{old.name, old.tags}]} do
        {kind, nil} when kind in [:summary, :distribution] ->
          metric = retyped[{old.name, old.tags |> Map.keys() |> Enum.sort(), old.unit}]
          metric && {metric, old.tags}

        {_, nil} ->
          nil

        {kind, {name, tags}} ->
          metric = defined[{name, kind, old.unit}]
          metric && {metric, tags}
      end
    end

    for {:ok, old} <- Store.File.headers(dir),
        not MapSet.member?(current, old.definition_hash),
        {metric, tags} <- [target.(old)],
        new = Series.header(metric, tags, tiers, old.created_at, offset),
        aside = Path.join([dir, "series", "#{new.id}.v#{Header.version()}.lkb"]),
        not File.exists?(aside),
        File.exists?(Store.File.path(dir, new.id)) or Store.File.create(dir, new) == :ok,
        do: File.rename(Store.File.path(dir, old.id), aside)

    :ok
  end

  @doc """
  Renames files that need copying, and newer or unconvertible ones, aside.
  Returns `{jobs, skipped}`: `jobs` are `{id, path, version}` to copy;
  `skipped` are `{id, reason}` for files left aside uncopied.
  """
  def plan(dir, converters, tiers, offset \\ 0) do
    series = Path.join(dir, "series")

    files =
      case File.ls(series),
        do: (
          {:ok, fs} -> fs
          _ -> []
        )

    current =
      for file <- files,
          Path.extname(file) == ".lkb",
          not Regex.match?(@aside, file),
          id = Path.rootname(file),
          path = Path.join(series, file),
          {:aside, version} <- [classify(path, tiers, offset)] do
        aside = Path.join(series, "#{id}.v#{version}.lkb")

        if File.exists?(aside) do
          {id, :conflict}
        else
          File.rename!(path, aside)
          nil
        end
      end

    asides =
      for file <- files ++ renamed(series, files),
          %{"id" => id, "version" => v} <- [Regex.named_captures(@aside, file)],
          uniq: true,
          do: {id, Path.join(series, file), String.to_integer(v)}

    {jobs, skipped} = Enum.split_with(asides, fn {_, _, v} -> copyable?(v, converters) end)
    reason = fn v -> if v > Header.version(), do: :unknown_version, else: :no_converter end

    {jobs, for({id, _, v} <- skipped, do: {id, reason.(v)}) ++ Enum.reject(current, &is_nil/1)}
  end

  # Files renamed by this call, which the earlier listing did not include.
  defp renamed(series, files) do
    case File.ls(series) do
      {:ok, now} -> now -- files
      _ -> []
    end
  end

  defp copyable?(v, converters),
    do:
      v == Header.version() or
        (v < Header.version() and
           Enum.all?(v..(Header.version() - 1), &Map.has_key?(converters, &1)))

  # :keep, {:aside, version}, or :keep for a corrupt file, which the header
  # listing reports.
  defp classify(path, tiers, offset) do
    with {:ok, fd} <- :file.open(path, [:read, :raw, :binary]),
         {:ok, bin} <- read_close(fd) do
      case {Header.peek_version(bin), Header.decode("x", bin)} do
        {v, {:ok, h}} ->
          same =
            h.fields == Row.layout(h.kind) and h.offset == offset and
              Enum.map(h.tiers, &{&1.step, &1.length}) == tiers

          if same, do: :keep, else: {:aside, v}

        {v, _} when is_integer(v) ->
          if v == Header.version(), do: :keep, else: {:aside, v}

        _ ->
          :keep
      end
    else
      _ -> :keep
    end
  end

  defp read_close(fd) do
    :file.pread(fd, 0, Header.size())
  after
    :file.close(fd)
  end

  @doc "The attributes of an old file's series in current terms, from its header."
  def header({_id, path, version}, converters) do
    with {:ok, attrs} <- reader(version, converters).header(path) do
      {attrs, []} = up({attrs, []}, version, converters)
      {:ok, attrs}
    end
  end

  @doc """
  Copies one series' old rows into the new file `header`. Rows whose step is
  not a tier of the new file, or older than that tier's reach, are dropped.
  """
  def copy({_id, path, version}, %Header{} = header, dir, converters, now) do
    conv = reader(version, converters)

    with {:ok, attrs} <- conv.header(path) do
      {_attrs, rows} = up({attrs, conv.rows(path, attrs, now)}, version, converters)

      writes =
        for tier <- header.tiers,
            from = Header.start(header, tier.step, now) - tier.step * (tier.length - 1),
            have = valid(dir, header, tier.step, from, now),
            {step, t, row} <- rows,
            # A row from another zone offset moves to the bucket that holds its start.
            t = Header.start(header, step, t),
            step == tier.step and t >= from and t <= now and not MapSet.member?(have, t),
            do: {header, step, t, row}

      writes = Enum.sort_by(writes, fn {_, _, t, _} -> -t end)

      with :ok <- Store.File.put(dir, writes),
           :ok <- sync(Store.File.path(dir, header.id)),
           do: File.rm(path)
    end
  end

  defp valid(dir, header, step, from, now) do
    for {t, row} <- Store.File.range(dir, header, step, from, now + step),
        row,
        into: MapSet.new(),
        do: t
  end

  defp sync(path) do
    with {:ok, fd} <- :file.open(path, [:read, :write, :raw, :binary]) do
      try do
        :file.sync(fd)
      after
        :file.close(fd)
      end
    end
  end

  defp reader(version, converters),
    do: if(version == Header.version(), do: __MODULE__, else: Map.fetch!(converters, version))

  defp up(data, version, converters) do
    Enum.reduce(version..(Header.version() - 1)//1, data, fn v, data -> converters[v].up(data) end)
  end

  # The current version's reader: a file whose row layout differs.

  @doc false
  def header(path) do
    with {:ok, bin} <- File.read(path),
         {:ok, h} <- Header.decode("old", binary_part(bin, 0, min(byte_size(bin), Header.size()))) do
      {:ok, Map.from_struct(%{h | id: nil}) |> Map.put(:path, path)}
    end
  end

  @doc false
  def rows(path, attrs, now) do
    # Store.File reads by id; the old file lives beside the new one.
    dir = path |> Path.dirname() |> Path.dirname()
    old = struct!(Header, %{attrs | id: Path.basename(path, ".lkb")} |> Map.delete(:path))

    for tier <- old.tiers,
        from = Header.start(old, tier.step, now) - tier.step * (tier.length - 1),
        {t, row} <- Store.File.range(dir, old, tier.step, from, now + tier.step),
        row,
        do: {tier.step, t, row}
  end
end
