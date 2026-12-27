defmodule StateagentWeb.Observatory.SourceLive do
  @moduledoc """
  Read-only source viewer for the project's own `lib/` tree, so the guide
  (and any curious operator) can jump from a concept to the
  exact code implementing it.

  Every line gets an `L<n>` DOM id and a self-anchor link, so guide links
  can deep-link (`…/loop.ex#L67`) and the targeted line is highlighted.

  Path whitelisting (lib/ only, `.ex`/`.exs`/`.heex`, no traversal or
  symlink escapes, size-capped) lives in
  `StateagentWeb.Observatory.SourceFiles`; anything it refuses redirects
  to the guide instead of rendering.
  """

  use StateagentWeb, :live_view

  import StateagentWeb.Observatory.Components

  alias StateagentWeb.Observatory.SourceFiles

  @impl true
  def mount(%{"path" => segments}, _session, socket) do
    case SourceFiles.fetch(segments) do
      {:ok, %{path: path, lines: lines}} ->
        {:ok, assign(socket, path: path, lines: lines, page_title: path)}

      {:error, reason} ->
        {:ok,
         socket
         |> put_flash(
           :error,
           "Not served by the source viewer (#{reason}) — only .ex/.exs/.heex files under lib/."
         )
         |> push_navigate(to: ~p"/observatory/guide")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <.observatory_nav active={:guide} />

      <header class="flex flex-wrap items-baseline gap-3">
        <h1 id="source-path" class="font-mono text-lg font-semibold">{@path}</h1>
        <span class="text-xs text-base-content/50">
          read-only, served from this running app's own lib/ tree
        </span>
        <span class="ms-auto text-xs text-base-content/40">
          {length(@lines)} lines · click a number to link to it
        </span>
      </header>

      <div
        id="source"
        class="overflow-x-auto rounded-box border border-base-300 bg-base-100 py-3 font-mono text-xs leading-5"
      >
        <div
          :for={{line, n} <- Enum.with_index(@lines, 1)}
          id={"L#{n}"}
          class="flex scroll-mt-24 px-3 target:bg-warning/20 hover:bg-base-200/60"
        >
          <a
            href={"#L#{n}"}
            class="w-12 shrink-0 select-none pe-4 text-right text-base-content/30 hover:text-base-content/70"
          >
            {n}
          </a>
          <span class="whitespace-pre">{line}</span>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
