defmodule Lookback do
  @moduledoc """
  Keeps LiveDashboard metrics history on local disk for 13 months.

  Add `Lookback` to the children of your Telemetry supervisor. See the
  README for the router options.
  """

  use Supervisor

  @doc false
  def child_spec(opts) do
    %{
      id: Keyword.get(opts, :name, __MODULE__),
      start: {__MODULE__, :start_link, [opts]},
      type: :supervisor,
      # Lookback must never take the host down: after its own restarts it stays down.
      restart: :temporary
    }
  end

  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    opts =
      opts
      |> Keyword.put_new(:name, __MODULE__)
      |> Keyword.put_new_lazy(:otp_app, fn ->
        case :application.get_application() do
          {:ok, app} -> app
          :undefined -> raise ArgumentError, "Lookback could not infer :otp_app; pass it as an option"
        end
      end)

    Supervisor.init([{Lookback.Flusher, opts}], strategy: :one_for_one)
  end

  @doc false
  def table(name) do
    :"#{name |> inspect() |> Macro.underscore() |> String.replace("/", "_")}_meta"
  end

  @doc false
  def config(name \\ __MODULE__), do: lookup(name, :config)

  @doc false
  def headers(name \\ __MODULE__) do
    :ets.select(table(name), [{{{:series, :_}, :"$1"}, [], [:"$1"]}])
  rescue
    ArgumentError -> []
  end

  defp lookup(name, key) do
    case :ets.lookup(table(name), key) do
      [{^key, value}] -> value
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end
end
