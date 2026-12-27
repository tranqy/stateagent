defmodule Stateagent.Repository do
  @moduledoc "Resolves repository-owned paths without consulting the process working directory."

  @doc """
  Returns the canonical runtime repository root.

  `:stateagent, :repository_root` may provide an absolute deployment root.
  Without an override, `default_root/0` derives it from the loaded OTP
  application's directory rather than the build machine's source path.
  """
  @spec root() :: String.t()
  def root do
    configured = Application.get_env(:stateagent, :repository_root, default_root())

    unless is_binary(configured) and Path.type(configured) == :absolute do
      raise ArgumentError, ":stateagent, :repository_root must be an absolute path"
    end

    expanded = Path.expand(configured)

    case Stateagent.Projects.canonical_directory(expanded) do
      {:ok, canonical} -> canonical
      {:error, _reason} -> expanded
    end
  end

  @doc "Derives the deployment root from the loaded Stateagent OTP application directory."
  @spec default_root() :: String.t()
  def default_root do
    app_dir = Application.app_dir(:stateagent)
    lib_dir = Path.dirname(app_dir)
    container = Path.dirname(lib_dir)
    possible_build_dir = Path.dirname(container)

    if Path.basename(lib_dir) == "lib" and Path.basename(possible_build_dir) == "_build" do
      Path.dirname(possible_build_dir)
    else
      container
    end
  end

  @doc "Returns the repository-local root for unprojected session workspaces."
  @spec temporary_root() :: String.t()
  def temporary_root, do: Path.join(root(), ".tmp")
end
