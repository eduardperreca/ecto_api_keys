defmodule Mix.Tasks.EctoApiKeys.Gen.Live do
  @shortdoc "Generates a LiveView for managing API keys"
  @moduledoc """
  Generates a LiveView where users list, create, rotate and revoke their API keys,
  and a test for it.

      mix ecto_api_keys.gen.live

  The generated code expects a Phoenix 1.8 app with `mix phx.gen.auth`: it reads
  the owner from `@current_scope.user` and uses the app's core components. The
  files are yours to change afterwards, for example to make keys belong to an
  organization instead of a user.

  Then add the route inside the `:require_authenticated_user` live session:

      live "/api_keys", ApiKeyLive.Index, :index
  """
  use Mix.Task

  @impl true
  def run(_args) do
    app = Mix.Project.config()[:app] || Mix.raise("Run this inside the app that owns the repo")
    base = app |> to_string() |> Macro.camelize()
    assigns = [app: base, web: base <> "Web", repo: base <> ".Repo"]
    templates = Application.app_dir(:ecto_api_keys, "priv/templates/ecto_api_keys.gen.live")

    for {template, target} <- [
          {"index.ex.eex", "lib/#{app}_web/live/api_key_live/index.ex"},
          {"index_test.exs.eex", "test/#{app}_web/live/api_key_live_test.exs"}
        ] do
      Mix.Generator.copy_template(Path.join(templates, template), target, assigns)
    end

    Mix.shell().info("""

    Add the route to lib/#{app}_web/router.ex, inside live_session :require_authenticated_user:

        live "/api_keys", ApiKeyLive.Index, :index
    """)
  end
end
