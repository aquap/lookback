defmodule Lookback.Store.Memory do
  @moduledoc false
  # Rows in an ETS table, for test runs: the same slots and ring sizes as
  # Store.File, and nothing on disk. The first argument of each function is the
  # table where Store.File takes a directory.

  def new(name), do: :ets.new(name, [:named_table, :public, read_concurrency: true])

  def create(table, header) do
    :ets.insert(table, {{:header, header.id}, header})
    :ok
  end

  def headers(table) do
    for {{:header, _}, header} <- :ets.match_object(table, {{:header, :_}, :_}), do: {:ok, header}
  end

  def put(table, rows) do
    :ets.insert(
      table,
      for {header, step, t, row} <- rows do
        {{header.id, step, slot(header, step, t)}, t, Map.put_new(row, :coverage, div(step, 60))}
      end
    )

    :ok
  end

  def range(table, header, step, from, to) do
    %{length: length} = Enum.find(header.tiers, &(&1.step == step))
    from = Lookback.Header.start(header, step, from)
    to = max(from, Lookback.Header.start(header, step, to + step - 1))
    # The ring holds at most `length` slots: the newest ones of the range.
    from = max(from, to - length * step)

    for t <- from..(to - step)//step, from < to, do: row(table, header, step, t)
  end

  defp row(table, header, step, t) do
    case :ets.lookup(table, {header.id, step, slot(header, step, t)}) do
      [{_, ^t, row}] -> {t, row}
      _ -> {t, nil}
    end
  end

  defp slot(header, step, t) do
    %{length: length} = Enum.find(header.tiers, &(&1.step == step))
    rem(div(t, step), length)
  end
end
