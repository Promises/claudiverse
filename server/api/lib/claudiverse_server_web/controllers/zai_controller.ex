defmodule ClaudiverseServerWeb.ZaiController do
  @moduledoc """
  GLM credentials (ClaudiverseServer.Zai), under /api/zai/keys: Z.ai Coding
  Plan keys and OpenCode Go credentials (ClaudiverseServer.OpencodeGo). Any
  sign-in reads them; adding, changing, checking and removing one is
  app-only, as GitHub tokens are. A key or token is never in an answer.
  """
  use ClaudiverseServerWeb, :controller

  alias ClaudiverseServer.{Accounts, OpencodeGo, Zai}

  # GET /api/zai/keys
  def index(conn, _params),
    do: json(conn, %{keys: Enum.map(Zai.list(conn.assigns.current_user.id), &Zai.view/1)})

  # PATCH /api/zai/keys/:id  any of {billing, priority, priority_until, models,
  # account, fleets} (Zai.update/2): the order the proxy tries the credential
  # in, the models it serves and the fleets whose seats it serves. null puts a
  # field back to its default (fleets: every seat; never for Numes).
  def update(conn, %{"id" => id} = params) do
    with :ok <- app_only(conn), {:ok, k} <- found(conn, id) do
      case Zai.update(k, Map.delete(params, "id")) do
        {:ok, k} -> json(conn, %{key: Zai.view(k)})
        {:error, {_field, why}} -> refuse(conn, :bad_request, why)
      end
    end
  end

  # POST /api/zai/keys/opencode-go  %{label, credential: <credential.json's object>}
  # The credential is stored as it is, not tried (OpencodeGo.add/3).
  def create_opencode_go(conn, params) do
    with :ok <- app_only(conn) do
      case OpencodeGo.add(conn.assigns.current_user.id, params["label"], params["credential"]) do
        {:ok, k} ->
          conn |> put_status(:created) |> json(%{key: Zai.view(k)})

        {:error, :vault} ->
          refuse(
            conn,
            :service_unavailable,
            "set CV_VAULT_KEY on the server first: credentials are never stored in the clear"
          )

        {:error, :bad_label} ->
          refuse(
            conn,
            :bad_request,
            "a label is 1-64 letters, digits, spaces, dots, dashes or underscores"
          )

        {:error, :taken} ->
          refuse(conn, :conflict, "a key with that label is already stored")

        {:error, {:bad_credential, why}} ->
          refuse(conn, :bad_request, "that is not an OpenCode Go credential: #{why}")
      end
    end
  end

  # POST /api/zai/keys/mistral  %{label}: Mistral's hosted GLM/DeepSeek through
  # the LiteLLM gateway, which holds the key (Zai.add_mistral/2).
  def create_mistral(conn, params) do
    with :ok <- app_only(conn) do
      # "key" (optional): the credential's own Mistral API key; without it the
      # credential goes through LiteLLM with the server's key.
      case Zai.add_mistral(conn.assigns.current_user.id, params["label"], params["key"]) do
        {:ok, k} ->
          conn |> put_status(:created) |> json(%{key: Zai.view(k)})

        {:error, :vault} ->
          refuse(conn, :service_unavailable, "set CV_VAULT_KEY on the server first")

        {:error, :bad_label} ->
          refuse(
            conn,
            :bad_request,
            "a label is 1-64 letters, digits, spaces, dots, dashes or underscores"
          )

        {:error, :bad_key} ->
          refuse(conn, :bad_request, "key must be a string (the Mistral API key)")

        {:error, :taken} ->
          refuse(conn, :conflict, "a key with that label is already stored")
      end
    end
  end

  # POST /api/zai/keys/vibe  %{label, bundle}: the operator's Vibe OIDC session
  # (Proxy.MistralVibe), whose requests draw the $300 allowance.
  def create_vibe(conn, params) do
    with :ok <- app_only(conn) do
      case Zai.add_vibe(conn.assigns.current_user.id, params["label"], params["bundle"]) do
        {:ok, k} ->
          conn |> put_status(:created) |> json(%{key: Zai.view(k)})

        {:error, :vault} ->
          refuse(conn, :service_unavailable, "set CV_VAULT_KEY on the server first")

        {:error, :bad_label} ->
          refuse(
            conn,
            :bad_request,
            "a label is 1-64 letters, digits, spaces, dots, dashes or underscores"
          )

        {:error, :taken} ->
          refuse(conn, :conflict, "a key with that label is already stored")

        {:error, :bad_bundle} ->
          refuse(conn, :bad_request, "the bundle needs a refresh_token and a non-empty id_token")
      end
    end
  end

  # POST /api/zai/keys/numes  %{label, key, fleets?, priority?}: a Numes API
  # key for its FREE models only (Proxy.Numes), for the seats of `fleets`
  # (default ["stadia-fw"]; never null). Its models' availability is read at
  # once (Zai.add_numes/4); the key is never in the answer.
  def create_numes(conn, params) do
    with :ok <- app_only(conn) do
      opts = [fleets: params["fleets"], priority: params["priority"]]

      case Zai.add_numes(conn.assigns.current_user.id, params["label"], params["key"], opts) do
        {:ok, k} ->
          conn |> put_status(:created) |> json(%{key: Zai.view(k)})

        {:error, :vault} ->
          refuse(conn, :service_unavailable, "set CV_VAULT_KEY on the server first")

        {:error, :bad_label} ->
          refuse(
            conn,
            :bad_request,
            "a label is 1-64 letters, digits, spaces, dots, dashes or underscores"
          )

        {:error, :bad_key} ->
          refuse(conn, :bad_request, "key must be the Numes API key (8-400 characters, no spaces)")

        {:error, {_field, why}} ->
          refuse(conn, :bad_request, why)

        {:error, :taken} ->
          refuse(conn, :conflict, "a key with that label is already stored")
      end
    end
  end

  # POST /api/zai/keys/omniroute  %{label, key, fleets?, priority?}: the
  # omniroute-free service's key (Proxy.Omniroute), for the seats of `fleets`
  # (default ["stadia-fw"]; never null) and runner workers only. Its models
  # are read from the service before it is stored (Zai.add_omniroute/4); the
  # key is never in the answer.
  def create_omniroute(conn, params) do
    with :ok <- app_only(conn) do
      opts = [fleets: params["fleets"], priority: params["priority"]]

      case Zai.add_omniroute(conn.assigns.current_user.id, params["label"], params["key"], opts) do
        {:ok, k} ->
          conn |> put_status(:created) |> json(%{key: Zai.view(k)})

        {:error, :vault} ->
          refuse(conn, :service_unavailable, "set CV_VAULT_KEY on the server first")

        {:error, :bad_label} ->
          refuse(conn, :bad_request, "a label is 1-64 letters, digits, spaces, dots, dashes or underscores")

        {:error, :bad_key} ->
          refuse(conn, :bad_request, "key must be the omniroute-free service key (8-400 characters, no spaces)")

        {:error, :taken} ->
          refuse(conn, :conflict, "a key with that label is already stored")

        {:error, {_field, why}} ->
          refuse(conn, :bad_request, why)

        # The service could not be reached, refused the key, or lists nothing.
        {:error, why} when is_binary(why) ->
          refuse(conn, :bad_request, why)
      end
    end
  end

  # POST /api/zai/keys/freebuff  %{label, bundle, fleets?, priority?}: a
  # Freebuff account bundle (the CLI account's authToken + device key as one
  # JSON object, Proxy.Freebuff), for the seats of `fleets` (default
  # ["stadia-fw"]; never null, like Numes — a free training-harvesting lane
  # never serves every fleet). The bundle is probed through the shim before it is
  # stored (Zai.add_freebuff/4); it is never in the answer.
  def create_freebuff(conn, params) do
    with :ok <- app_only(conn) do
      opts = [fleets: params["fleets"], priority: params["priority"]]

      case Zai.add_freebuff(conn.assigns.current_user.id, params["label"], params["bundle"], opts) do
        {:ok, k} ->
          conn |> put_status(:created) |> json(%{key: Zai.view(k)})

        {:error, :vault} ->
          refuse(conn, :service_unavailable, "set CV_VAULT_KEY on the server first")

        {:error, :bad_label} ->
          refuse(conn, :bad_request, "a label is 1-64 letters, digits, spaces, dots, dashes or underscores")

        {:error, :bad_key} ->
          refuse(conn, :bad_request, "the bundle must be the Freebuff account JSON (token + device key)")

        {:error, {_field, why} = e} when not is_binary(e) ->
          refuse(conn, :bad_request, why)

        {:error, why} when is_binary(why) ->
          refuse(conn, :bad_request, why)

        {:error, :taken} ->
          refuse(conn, :conflict, "a key with that label is already stored")
      end
    end
  end

  # POST /api/zai/keys  %{label, key}
  # POST /api/zai/keys/:id/billing {billing: "plan" | "balance"}: what the
  # key draws on, and so whether the plan's windows stop it in the proxy.
  def billing(conn, %{"id" => id} = params) do
    with :ok <- app_only(conn) do
      case Zai.get(conn.assigns.current_user.id, id) do
        nil ->
          refuse(conn, :not_found, "no such key")

        k ->
          case Zai.set_billing(k, params["billing"]) do
            {:ok, k} -> json(conn, %{key: Zai.view(k)})
            {:error, :bad_billing} -> refuse(conn, :bad_request, "billing is plan or balance")
          end
      end
    end
  end

  def create(conn, params) do
    with :ok <- app_only(conn) do
      case Zai.add(conn.assigns.current_user.id, params["label"], params["key"]) do
        {:ok, k} ->
          conn |> put_status(:created) |> json(%{key: Zai.view(k)})

        {:error, :vault} ->
          refuse(
            conn,
            :service_unavailable,
            "set CV_VAULT_KEY on the server first: keys are never stored in the clear"
          )

        {:error, :bad_label} ->
          refuse(
            conn,
            :bad_request,
            "a label is 1-64 letters, digits, spaces, dots, dashes or underscores"
          )

        {:error, :bad_key} ->
          refuse(conn, :bad_request, "that is not a Z.ai API key")

        {:error, :taken} ->
          refuse(conn, :conflict, "a key with that label is already stored")

        {:error, {:zai, why}} ->
          refuse(conn, :unprocessable_entity, why)
      end
    end
  end

  # POST /api/zai/keys/:id/check
  def check(conn, %{"id" => id}) do
    with :ok <- app_only(conn), {:ok, k} <- found(conn, id) do
      {:ok, k} = Zai.check(k)
      json(conn, %{key: Zai.view(k)})
    end
  end

  # DELETE /api/zai/keys/:id
  def delete(conn, %{"id" => id}) do
    with :ok <- app_only(conn), {:ok, k} <- found(conn, id) do
      {:ok, _} = Zai.delete(k)
      json(conn, %{deleted: k.id})
    end
  end

  # {:ok, key}, or the refused conn (a with/else-less `with` returns it as is).
  defp found(conn, id) do
    with {n, ""} <- Integer.parse(to_string(id)),
         %Zai.Key{} = k <- Zai.get(conn.assigns.current_user.id, n) do
      {:ok, k}
    else
      _ -> refuse(conn, :not_found, "no such key")
    end
  end

  defp app_only(conn) do
    if Accounts.app_powers?(conn.assigns[:token_context]),
      do: :ok,
      else: refuse(conn, :forbidden, "Z.ai keys are app-only")
  end

  defp refuse(conn, status, error),
    do: conn |> put_status(status) |> json(%{error: error}) |> halt()

  @doc """
  `GET /api/zai/routes`: what each GLM/DeepSeek provider has delivered over the
  last 14 days, per model: outcomes, the largest prompt served, the slowest
  first byte, and the size limit in force (Proxy.GlmRoutes).
  """
  def routes(conn, _params),
    do: json(conn, %{routes: ClaudiverseServer.Proxy.GlmRoutes.summary()})

end
