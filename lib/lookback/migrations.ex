defmodule Lookback.Migrations do
  @moduledoc false
  # Reads schema_migrations from each Ecto repo of the app, for migration markers.

  @query "SELECT version, inserted_at FROM schema_migrations"

  @doc "Repos listed under the app's `:ecto_repos` that can run SQL."
  def repos(otp_app) do
    for repo <- Application.get_env(otp_app, :ecto_repos, []),
        Code.ensure_loaded?(repo) and function_exported?(repo, :query, 2),
        do: repo
  end

  @doc "Repos whose process is running; phx.new starts the Repo after Telemetry."
  def running(repos), do: Enum.filter(repos, &GenServer.whereis/1)

  @doc "Runs the query on each repo: `[{repo, rows | {:error, reason}}]`. Never raises."
  def read(repos) do
    for repo <- repos do
      result =
        try do
          case repo.query(@query, []) do
            {:ok, %{rows: rows}} -> rows
            {:error, error} -> {:error, error}
          end
        catch
          kind, reason -> {:error, Exception.format_banner(kind, reason)}
        end

      {repo, result}
    end
  end

  @doc "Migration events for versions not in `known` (a set of `{repo, version}`)."
  def new_events(results, known) do
    for {repo, rows} <- results,
        is_list(rows),
        [version, inserted_at] <- rows,
        repo = inspect(repo),
        version = to_string(version),
        {repo, version} not in known,
        at = unix(inserted_at) do
      {at, :migration, %{repo: repo, version: version}}
    end
    |> Enum.sort()
  end

  # Ecto writes inserted_at as a naive UTC datetime; a raw query on SQLite returns it
  # as ISO 8601 text. A row whose time can't be read gives nil and is skipped.
  defp unix(%NaiveDateTime{} = t), do: t |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix()
  defp unix(%DateTime{} = t), do: DateTime.to_unix(t)

  defp unix(t) when is_binary(t) do
    case NaiveDateTime.from_iso8601(t) do
      {:ok, t} -> unix(t)
      {:error, _} -> nil
    end
  end

  defp unix(_), do: nil
end
