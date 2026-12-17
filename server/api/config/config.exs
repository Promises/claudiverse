# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

# Request parameters are logged at debug level: never a password, a token
# (a pasted GitHub token, a join code's seat token), a key (a Trello API key,
# a Z.ai key: both arrive as "key") or a secret. A name is filtered when it
# CONTAINS one of these.
config :phoenix, :filter_parameters, ["password", "token", "secret", "key"]

config :claudiverse_server,
  ecto_repos: [ClaudiverseServer.Repo],
  generators: [timestamp_type: :utc_datetime]

# Configures the endpoint
config :claudiverse_server, ClaudiverseServerWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [json: ClaudiverseServerWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: ClaudiverseServer.PubSub,
  live_view: [signing_salt: "9ofN5hZG"]

# Configures Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
