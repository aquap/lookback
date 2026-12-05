defmodule Lookback.Events do
  @moduledoc false
  # events.log: the markers drawn on charts. Append-only; each record is
  #   length :: u16 | term | crc32 :: u32
  # with term {at, kind, data}. Kinds are stored as integers, so reading the
  # file never creates an atom.

  @kinds [boot: 1, deploy: 2, restart: 3, migration: 4, mark: 5, warning: 6]

  def path(dir), do: Path.join(dir, "events.log")

  def append(dir, events) do
    iodata =
      for event <- events do
        bin = encode(event)
        <<byte_size(bin)::little-16, bin::binary, :erlang.crc32(bin)::little-32>>
      end

    File.write(path(dir), iodata, [:append, :binary])
  end

  defp encode({at, kind, data}), do: :erlang.term_to_binary({at, @kinds[kind], data})

  @doc "Whether an event's record fits the 16-bit length; a longer one would hide every record after it."
  def fits?(event), do: byte_size(encode(event)) <= 0xFFFF

  @doc """
  Reads every valid record, stopping at a torn or corrupt tail. A record that
  is intact but cannot be decoded, such as one naming an atom the running code
  does not have, is skipped.
  """
  def read(dir) do
    case File.read(path(dir)) do
      {:ok, bin} -> decode(bin, [])
      {:error, _} -> []
    end
  end

  defp decode(<<n::little-16, bin::binary-size(n), crc::little-32, rest::binary>>, acc) do
    with {:crc, true} <- {:crc, :erlang.crc32(bin) == crc},
         {at, kind, data} when is_integer(at) and is_map(data) <- safe(bin),
         {kind, _} <- List.keyfind(@kinds, kind, 1) do
      decode(rest, [{at, kind, data} | acc])
    else
      {:crc, false} -> Enum.reverse(acc)
      _ -> decode(rest, acc)
    end
  end

  defp decode(_tail, acc), do: Enum.reverse(acc)

  defp safe(bin) do
    :erlang.binary_to_term(bin, [:safe])
  rescue
    ArgumentError -> nil
  end

  @doc "SHA-256 over the sorted `{module, md5}` of every module in `app`."
  def fingerprint(app) do
    modules = Application.spec(app, :modules) || []

    modules
    |> Enum.sort()
    |> Enum.map(&{&1, md5(&1)})
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp md5(module) do
    module.module_info(:md5)
  rescue
    UndefinedFunctionError -> nil
  end

  @doc "The events to append at boot, given the log so far."
  def boot_events(log, fingerprint, vsn, now) do
    boot = {now, :boot, %{fingerprint: fingerprint}}

    case log |> Enum.filter(&match?({_, :boot, _}, &1)) |> List.last() do
      nil -> [boot]
      {_, :boot, %{fingerprint: ^fingerprint}} -> [boot, {now, :restart, %{}}]
      _ -> [boot, {now, :deploy, %{fingerprint: fingerprint, vsn: vsn}}]
    end
  end
end
