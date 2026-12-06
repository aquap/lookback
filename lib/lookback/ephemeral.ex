defmodule Lookback.Ephemeral do
  @moduledoc false
  # Whether a directory is likely to be lost on redeploy or reboot.

  # Under the release, under the system temporary directory, or on a tmpfs or
  # overlay mount (a container's writable layer).
  def path?(dir) do
    dir = Path.expand(dir)
    under? = &String.starts_with?(dir <> "/", Path.expand(&1) <> "/")

    under?.(to_string(:code.root_dir())) or under?.(System.tmp_dir!()) or
      mount_type(dir) in ["tmpfs", "overlay"]
  end

  defp mount_type(dir) do
    case File.read("/proc/mounts") do
      {:ok, mounts} ->
        mounts
        |> String.split("\n", trim: true)
        |> Enum.map(&String.split/1)
        |> Enum.filter(fn [_dev, point | _] ->
          String.starts_with?(dir <> "/", String.trim_trailing(point, "/") <> "/")
        end)
        |> Enum.max_by(fn [_dev, point | _] -> byte_size(point) end, fn -> nil end)
        |> case do
          [_dev, _point, type | _] -> type
          nil -> nil
        end

      {:error, _} ->
        nil
    end
  end
end
