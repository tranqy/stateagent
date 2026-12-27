defmodule Stateagent.Tools.ReadFile do
  @moduledoc "Reads a file from the session workspace (truncated past 50 kB)."

  @behaviour Stateagent.Tool

  alias Stateagent.Tools.Containment

  @max_bytes 50_000

  @impl true
  def name, do: "read_file"

  @impl true
  def description do
    "Read a file from the session workspace and return its contents as text. " <>
      "Large files are truncated to the first #{@max_bytes} bytes."
  end

  @impl true
  def parameters do
    %{
      "type" => "object",
      "properties" => %{
        "path" => %{
          "type" => "string",
          "description" => "Path of the file to read, relative to the session workspace"
        }
      },
      "required" => ["path"]
    }
  end

  @impl true
  def requires_approval?, do: false

  @impl true
  def run(%{"path" => path}, context) do
    with {:ok, path} <- Containment.resolve(path, context),
         {:ok, size} <- regular_file_size(path),
         {:ok, prefix} <- read_prefix(path) do
      to_text(prefix, size, path)
    end
  end

  def run(_input, _context) do
    {:error, "invalid input for tool read_file: required field missing"}
  end

  # Devices and FIFOs could block or never end.
  defp regular_file_size(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} -> {:ok, size}
      {:ok, %File.Stat{type: :directory}} -> read_error(path, :eisdir)
      {:ok, _stat} -> {:error, "could not read #{path}: not a regular file"}
      {:error, reason} -> read_error(path, reason)
    end
  end

  # One byte past the limit tells a truncated read from a complete one.
  defp read_prefix(path) do
    case File.open(path, [:read, :raw, :binary], &:file.read(&1, @max_bytes + 1)) do
      {:ok, {:ok, prefix}} -> {:ok, prefix}
      {:ok, :eof} -> {:ok, ""}
      {:ok, {:error, reason}} -> read_error(path, reason)
      {:error, reason} -> read_error(path, reason)
    end
  end

  defp to_text(prefix, size, path) when byte_size(prefix) > @max_bytes do
    case :unicode.characters_to_binary(binary_part(prefix, 0, @max_bytes)) do
      text when is_binary(text) -> {:ok, truncated(text, size)}
      # The limit fell inside a character: keep the whole ones before it.
      {:incomplete, text, _rest} -> {:ok, truncated(text, size)}
      {:error, _text, _rest} -> not_text(path)
    end
  end

  defp to_text(contents, _size, path),
    do: if(String.valid?(contents), do: {:ok, contents}, else: not_text(path))

  defp truncated(text, size) do
    text <>
      "\n\n[truncated: showing first #{byte_size(text)} of " <>
      "#{max(size, @max_bytes + 1)} bytes]"
  end

  defp not_text(path), do: {:error, "could not read #{path}: not UTF-8 text"}

  defp read_error(path, reason),
    do: {:error, "could not read #{path}: #{:file.format_error(reason)}"}
end
