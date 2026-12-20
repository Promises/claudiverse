defmodule ClaudiverseServerWeb.ProxyPlug do
  @moduledoc """
  An observing pass-through proxy between Claude Code and the Anthropic API,
  mounted at `/proxy`. A seat opts in at launch:

      ANTHROPIC_BASE_URL=http://<server>/proxy/seat/<title>
      ANTHROPIC_CUSTOM_HEADERS="X-Claudiverse-Token: <claudiverse api token>"
      CLAUDE_CODE_GATEWAY_HINT_HEADERS=1

  Nothing else about the seat changes — binary, sidecar, cv-spawn and runner
  stay as they are — so this runs BESIDE the patched-binary system. A seat can
  feed both, and the two are compared on the same traffic.

  Mounted in the endpoint BEFORE `Plug.Parsers`: the body must reach the API
  byte for byte, and a request body here is the whole conversation (hundreds
  of KB, several MB late in a long session).

  ## Invariants

  - Observation never touches the traffic. Bytes are forwarded as they arrive;
    parsing and bookkeeping happen in `ClaudiverseServer.Proxy.Observer`, by
    cast, so neither a parse failure nor SQLite is ever on the path of a model
    call.
  - A seat's own `Authorization` goes upstream untouched and is never stored.
  - A seat that sends the placeholder `Bearer cv-pool`
    (`CLAUDE_CODE_OAUTH_TOKEN=cv-pool`) is a POOLED seat: its requests go out
    with the pool's current token (`ClaudiverseServer.Proxy.Credentials`), and
    a 401/429 is held, reported and retried on the next account instead of
    reaching Claude Code. Pool tokens leave the server only towards the API,
    and (since 2026-12-08) as current ACCESS tokens to a host agent over its
    own host channel (HostChannel "pool_tokens", AnthropicAuths.host_pool/1),
    for its local relay to reach the API with while this server cannot.
    Never to a seat, never over HTTP, never a refresh token.
  - A seat that keeps its OWN login and sends `X-Claudiverse-Pool: 1` is
    pooled the same way: its model requests go out with the pool's token
    (its own is replaced, never relayed), with the same failover. The seat
    needs its own login for what never reaches the proxy: Claude Code's
    feature flags are fetched from api.anthropic.com directly, and a seat
    holding only the placeholder falls back to anonymous flags, which turns
    plugin mods off (the claudiverse-seat mod, profiles' stock+mod runtime).
  - `X-Claudiverse-Observe: off` relays without observing: a seat that
    mirrors itself (the mod) would otherwise be recorded twice.
  - The claudiverse token is required. Without it this would be an open relay
    to the Anthropic API for anything on the network.
  - Which path a request is (a model call, a thread's, a side call such as
    count_tokens) is asked of `Request.endpoint/2` only; nothing here matches
    a path itself.
  - A server-side thread (`/v1/messages/threads/<id>/messages`) of a pooled
    seat runs on the account that created it, or is refused 404, never failed
    over (Proxy.Threads); one for a GLM or Mistral model is refused 404 before
    anything is sent.
  - A request whose top-level model is a GLM model (`glm-…`, Proxy.Glm) goes
    to Z.ai's Anthropic-compatible endpoint with one of the seat's user's Z.ai
    keys, or to OpenCode Go's with one of their OpenCode Go credentials
    (Proxy.ZaiKeys picks, by priority), from any seat, pooled or not. It never
    leases, cools or is recorded against an Anthropic account, and the seat's
    own Anthropic credential never goes to either. Every other request takes
    exactly the path it took before GLM existed (operator, 2026-11-12).
  """
  @behaviour Plug

  import Plug.Conn
  require Logger

  alias ClaudiverseServer.Accounts
  alias ClaudiverseServer.AutoResume
  alias ClaudiverseServer.OpencodeGo
  alias ClaudiverseServer.AnthropicAuths
  alias ClaudiverseServer.Proxy.{Credentials, Glm, GlmRoutes, KeepOnline, Observer, Request, Threads, ZaiKeys}
  alias ClaudiverseServer.{SeatSettings, UsageStats}
  alias ClaudiverseServer.Proxy.MistralVibe
  alias ClaudiverseServer.Proxy.Numes
  alias ClaudiverseServer.Proxy.Omniroute
  alias ClaudiverseServer.Proxy.Freebuff
  alias ClaudiverseServer.Proxy.OpencodeGo, as: GoRequest
  alias ClaudiverseServer.Proxy.Mistral, as: MistralRequest

  @finch ClaudiverseServer.Proxy.Finch
  @hop_by_hop ~w(connection keep-alive proxy-connection transfer-encoding upgrade te trailer host content-length)
  # Consumed here, never passed on. accept-encoding is dropped so the API
  # answers uncompressed and the stream can be read as it passes.
  @strip_upstream ~w(x-claudiverse-token x-claudiverse-seat x-claudiverse-provides x-claudiverse-pool x-claudiverse-observe x-claudiverse-glm-provider x-claudiverse-fleet accept-encoding)
  @provides ~w(mirror idle compact)
  @max_body 64 * 1024 * 1024
  # Accounts one request may try before its 429 is relayed as-is.
  @pool_attempts 3
  # Z.ai keys one GLM request may try when each answers that its plan is spent.
  @zai_attempts 3
  # Mistral's short rate limit (ask_holding/6): how long one request is held
  # in all, the first wait without a Retry-After (doubling after), and the
  # longest a credential is marked once the hold is used up. App env
  # :mistral_rate_hold_ms, :mistral_rate_backoff_ms, :mistral_rate_mark_s.
  @mistral_rate_hold_ms 45_000
  @mistral_rate_backoff_ms 2_000
  @mistral_rate_mark_s 10

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{path_info: ["proxy", "_status"]} = conn, _opts) do
    with {:ok, _user} <- authenticate(conn) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(%{sessions: Observer.status()}))
      |> halt()
    else
      _ ->
        conn
        |> api_error(403, "permission_error", "cv-proxy: missing or invalid X-Claudiverse-Token")
        |> halt()
    end
  end

  def call(%Plug.Conn{path_info: ["proxy" | parts]} = conn, _opts) do
    case authenticate(conn) do
      {:ok, user} ->
        {seat, path} = Request.route(parts, conn.req_headers)
        proxy(conn, user, seat, path)

      # Claude Code's reachability probe (HEAD <base>/api/hello) carries none
      # of ANTHROPIC_CUSTOM_HEADERS, so it can never authenticate, and a 403
      # read as "API unreachable". It carries and reveals nothing: answer it.
      :error ->
        if conn.method in ["HEAD", "GET"] and Enum.take(parts, -2) == ["api", "hello"],
          do: conn |> send_resp(200, "") |> halt(),
          else: refuse(conn)
    end
  end

  def call(conn, _opts), do: conn

  # 403, not 401: a 401 tells Claude Code its OAuth token is bad and starts a
  # refresh, which is not what went wrong.
  defp refuse(conn),
    do:
      conn
      |> api_error(403, "permission_error", "cv-proxy: missing or invalid X-Claudiverse-Token")
      |> halt()

  defp authenticate(conn) do
    with token when is_binary(token) <- Request.header(conn.req_headers, "x-claudiverse-token"),
         {:ok, user} <- Accounts.fetch_user_by_api_token(token) do
      {:ok, user}
    else
      _ -> :error
    end
  end

  defp proxy(conn, user, seat, path) do
    case read_full_body(conn, []) do
      {:ok, body, conn} ->
        endpoint = Request.endpoint(path, body)

        conn =
          conn
          |> assign(:usage_ctx, %{user_id: user.id, seat: seat})
          |> assign(:endpoint, endpoint)

        if thread?(endpoint), do: notice_thread(conn, seat, endpoint, body)

        observe =
          if Request.header(conn.req_headers, "x-claudiverse-observe") == "off",
            do: nil,
            else: observe_request(conn, user, seat, endpoint, body)

        resume = resume_key(conn, user, seat, endpoint, body)

        cond do
          # A thread lives at Anthropic; no GLM or Mistral provider has one.
          (model = Glm.model(path, body)) && thread?(endpoint) ->
            thread_unservable(conn, endpoint, model, observe)

          (model = Glm.model(path, body)) && MistralRequest.mistral?(model) ->
            forward_mistral(conn, path, body, model, observe, resume)

          model = Glm.model(path, body) ->
            forward_glm(conn, user, seat, path, body, model, observe, resume)

          true ->
            # Anthropic-bound. GLM and Mistral took their own branches above
            # and are forwarded untouched. The dash block is added ONLY on the
            # API-key path (pad_system from pooled_attempt's lease context):
            # it defeats the key's Claude-Code detector, but on OAuth leases
            # the SAME block is a trip wire — measured live 2026-11-27, same
            # token, same request, 200 without and a bare 429 {"error":"Error"}
            # with it. The padding went live at 15:09 and every pooled seat
            # started seeing bare 429s from then on.
            if pooled?(conn.req_headers),
              do: forward_pooled(conn, path, body, observe, seat, resume),
              else: forward(conn, path, body, observe, nil, resume)
        end

      {:error, reason} ->
        conn |> api_error(413, "request_too_large", "cv-proxy: #{inspect(reason)}") |> halt()
    end
  end

  # --- Pooled seats ----------------------------------------------------------

  defp pooled?(headers) do
    Request.header(headers, "authorization") == "Bearer " <> Credentials.placeholder() or
      Request.header(headers, "x-claudiverse-pool") == "1"
  end

  #
  # The seat sent the placeholder; the request goes out with the pool's current
  # token. A 429 or 401 arrives as a status line before any body, so it is HELD
  # rather than relayed: the pool is told, and the same request is retried on
  # the account it hands back. Claude Code never sees the 429.

  defp forward_pooled(conn, path, body, observe, seat, resume) do
    case conn.assigns[:endpoint] do
      {:thread, id, kind} when kind != :create ->
        forward_pooled_thread(conn, path, body, observe, seat, resume, id)

      # Everything else, a thread's create included: nothing exists at
      # Anthropic yet, so a create may fail over like any request, and is
      # pinned to whichever account answers it (anthropic_relay_opts/4).
      _ ->
        case Credentials.current(seat) do
          {:ok, lease} ->
            pooled_attempt(conn, path, body, observe, seat, lease, @pool_attempts, resume, false)

          {:error, reason} ->
            no_pool_account(conn, reason, resume)
        end
    end
  end

  # --- Server-side threads (Proxy.Threads) -------------------------------------
  #
  # A continue (or a thread request of a kind not known here) goes to the
  # account its thread is pinned to, and to no other: a thread created on one
  # account does not exist on another (ASSUMED; no real thread request seen
  # yet). When that account cannot be leased, or answers that its limit is
  # reached (cooled as any 429 is), or refuses the token, the seat gets a 404
  # not_found_error, which is what an expired or unknown thread would get:
  # Claude Code must already recover from that by starting a new thread with
  # the whole history (ASSUMED: we could not see which answer its
  # RouteTurnedAwayError fallback reacts to). An unpinned continue (the pins
  # are in memory; after a restart) goes to the current lease, still without
  # failover; whatever Anthropic answers is relayed, and a 2xx pins it there.

  defp forward_pooled_thread(conn, path, body, observe, seat, resume, id) do
    lease =
      case Threads.lookup(id) do
        {:ok, %{auth_id: auth_id, label: label}} ->
          with {:error, reason} <- Credentials.pinned(auth_id, seat), do: {:unavailable, label, reason}

        :none ->
          Credentials.current(seat)
      end

    case lease do
      {:ok, lease} ->
        thread_attempt(conn, path, body, observe, seat, lease, resume, id)

      {:unavailable, label, reason} ->
        Logger.warning("[proxy] thread #{id} (via #{seat}) is pinned to #{label}, which cannot be leased (#{inspect(reason)}); answered 404")
        thread_gone(conn, id, "#{label}: #{reason_words(reason)}", observe)

      {:error, reason} ->
        no_pool_account(conn, reason, resume)
    end
  end

  # One account, one try. A short or request-specific 429 is relayed as any
  # other (Claude Code retries it, on the same thread).
  defp thread_attempt(conn, path, body, observe, seat, lease, resume, id) do
    body = if lease.kind == "api_key", do: pad_system(conn, path, body), else: body

    case forward(conn, path, body, observe, lease, resume) do
      {:held, %{status: 429} = acc} ->
        if limit_reached?(acc.headers) and not request_refused?(acc) do
          Logger.warning("[proxy] #{lease.label} 429 limit reached on thread #{id} (via #{seat}); cooled, answered 404, no failover")
          Credentials.pinned_refused(lease.auth_id, resets_at(acc.headers), seat)
          thread_gone(acc.conn, id, "#{lease.label}: limit reached", observe)
        else
          relay_held(acc, observe)
        end

      {:held, %{status: 400} = acc} when lease.kind == "api_key" ->
        if spend_refused?(acc) do
          Logger.warning("[proxy] API key #{lease.label} refused for spend on thread #{id} (via #{seat}); cooled, answered 404")
          Credentials.pinned_refused(lease.auth_id, spend_resumes_at(acc, lease.auth_id), seat, "API key spend limit or credit reached (400 via proxy)")
          thread_gone(acc.conn, id, "#{lease.label}: spend limit reached", observe)
        else
          relay_held(acc, observe)
        end

      {:held, %{status: 401} = acc} ->
        # The token is dead now: refreshed when it is the pool's current
        # lease, as for any request; the thread is not retried on it.
        Logger.warning("[proxy] #{lease.label} answered 401 on thread #{id} (via #{seat}); answered 404")
        Credentials.unauthorized(lease.auth_id, seat)
        thread_gone(acc.conn, id, "#{lease.label}: token refused", observe)

      {:held, acc} ->
        relay_held(acc, observe)

      %Plug.Conn{} = conn ->
        conn
    end
  end

  defp thread_gone(conn, id, why, observe),
    do: thread_refused(conn, "cv-proxy: thread #{id} is held by an account that is not available (#{why}); start a new thread", observe)

  defp thread_unservable(conn, {:thread, id, kind}, model, observe) do
    provider = if MistralRequest.mistral?(model), do: "Mistral", else: "the GLM/DeepSeek providers"
    Logger.warning("[proxy] thread #{id} (#{kind}) for #{model}: threads are not available on #{provider}; answered 404")

    thread_refused(
      conn,
      "cv-proxy: threads are not available on #{provider} (model #{model}); send the conversation without a thread",
      observe
    )
  end

  # Anthropic's own shape for an unknown resource, and the observer hears it
  # as an answer (it counted the request in flight).
  defp thread_refused(conn, message, observe) do
    raw = Jason.encode!(%{type: "error", error: %{type: "not_found_error", message: message}})
    finish_observe(observe, %{status: 404, headers: [{"content-type", "application/json"}], chunks: raw, aborted: false})

    conn
    |> put_resp_header("x-should-retry", "false")
    |> api_error(404, "not_found_error", message)
    |> halt()
  end

  defp reason_words(:cooling), do: "cooling down"
  defp reason_words(:needs_reauth), do: "needs re-authorization"
  defp reason_words(:removed), do: "removed from the pool"
  defp reason_words(other), do: inspect(other)

  defp thread?(endpoint), do: match?({:thread, _, _}, endpoint)

  defp thread_kind({:thread, _id, kind}), do: kind
  defp thread_kind(_endpoint), do: nil

  # The operator hears that Claude Code uses threads: the first one this boot,
  # then at most daily (Threads.notice?/0). The same channel as the pool's own
  # events (@pool and @pool:* watchers, Notifications.Router). Never content:
  # seat, kind, model and the path's shape.
  defp notice_thread(conn, seat, {:thread, _id, kind}, body) do
    if Threads.notice?() do
      model = request_model(body) || "?"
      shape = "#{conn.method} /v1/messages/threads/{id}/messages"

      text =
        "THREAD API seen: Claude Code sent #{shape} (seat #{seat || "?"}, #{kind}, #{model}); " <>
          "the proxy pins pooled threads to their account and answers 404 when it is unavailable; verify behaviour"

      Logger.warning("[proxy] " <> text)

      Phoenix.PubSub.broadcast(
        ClaudiverseServer.PubSub,
        AnthropicAuths.pool_topic(),
        {"pool", %{"change" => "thread_api", "seat" => seat, "kind" => to_string(kind), "model" => model, "text" => text}}
      )
    end
  rescue
    e -> Logger.warning("[proxy] thread notice failed: #{Exception.message(e)}")
  end

  # `failed_over` is whether this request already moved off an account on a
  # 429: a second account refusing the SAME request is evidence about the
  # request, not about that account.
  defp pooled_attempt(conn, path, body, observe, seat, lease, left, resume, failed_over) do
    # Only an API-key lease gets the dash block ahead of the system prompt: it
    # defeats the key's Claude-Code detector. On an OAuth lease the same block
    # IS the detector's trip wire (see the comment in proxy/4).
    body = if lease.kind == "api_key", do: pad_system(conn, path, body), else: body

    case forward(conn, path, body, observe, lease, resume) do
      {:held, %{status: 429} = acc} when left > 1 ->
        cond do
          not limit_reached?(acc.headers) ->
            # A short or unexplained 429 is not an exhausted account. Cooling one
            # for it would take a healthy account out for 15 minutes; Claude
            # Code's own retry handles it.
            relay_held(acc, observe)

          request_refused?(acc) or failed_over ->
            # 🔴 MEASURED 2026-10-19: Nvidia-Shield on claude-sonnet-4-6[1m]
            # got "429 Usage credits are required for long context requests".
            # The proxy read it as a spent account, cooled Personal until the
            # reset it carried (2026-11-01), failed over, got the same 429 from
            # Work and cooled that too: every pooled seat got :no_available_auth,
            # on each of that seat's turns. The refusal is about what this
            # request asks for; every account gives the same answer. Only the
            # seat that asked gets it.
            # The second-account rule is the net for a refusal the message
            # pattern does not know. Its cost: two genuinely spent accounts in a
            # row leave the second leasable until the usage poll measures it,
            # and its seats get the 429 they would have got anyway.
            Logger.warning(
              "[proxy] #{lease.label} 429 (via #{seat}) refuses the request, not the account; " <>
                "relayed, nothing cooled (#{refusal_note(acc, failed_over)})"
            )

            relay_held(acc, observe)

          true ->
            case Credentials.rate_limited(lease.auth_id, resets_at(acc.headers), seat) do
              {:ok, next} ->
                pooled_attempt(acc.conn, path, body, observe, seat, next, left - 1, resume, true)

              {:error, _} ->
                relay_held(acc, observe)
            end
        end

      # A keep-online Sonnet fallback the API refused: DeepSeek takes it.
      {:held, %{status: 400} = acc} when lease.kind != "api_key" and is_function(acc.conn.assigns.keep_online_refused, 2) ->
        acc.conn.assigns.keep_online_refused.(acc.conn, error_message(acc) || "400")

      {:held, %{status: 400} = acc} when left > 1 ->
        if spend_refused?(acc) do
          until = spend_resumes_at(acc, lease.auth_id)

          Logger.warning(
            "[proxy] API key #{lease.label} refused for spend (via #{seat}): #{inspect(error_message(acc))}; " <>
              "cooling until #{until}"
          )

          case Credentials.rate_limited(lease.auth_id, until, seat, "API key spend limit or credit reached (400 via proxy)") do
            {:ok, next} ->
              pooled_attempt(acc.conn, path, body, observe, seat, next, left - 1, resume, true)

            {:error, _} ->
              relay_held(acc, observe)
          end
        else
          relay_held(acc, observe)
        end

      {:held, %{status: 401} = acc} when left > 1 ->
        case Credentials.unauthorized(lease.auth_id, seat) do
          {:ok, next} ->
            pooled_attempt(
              acc.conn,
              path,
              body,
              observe,
              seat,
              next,
              left - 1,
              resume,
              failed_over
            )

          {:error, _} ->
            relay_held(acc, observe)
        end

      {:held, acc} ->
        relay_held(acc, observe)

      %Plug.Conn{} = conn ->
        conn
    end
  end

  # Fail over only when the account itself is spent: the API says so, or its
  # reset is more than a minute out. Same threshold the sidecar's 012 used
  # ("Don't switch for a short wait"), measured there to be the right call.
  defp limit_reached?(headers) do
    Request.header(headers, "anthropic-ratelimit-unified-status") == "rejected" or
      case resets_at(headers) do
        %DateTime{} = at -> DateTime.diff(at, DateTime.utc_now()) > 60
        nil -> false
      end
  end

  # A 429 that names a feature the request needs (1M context on a model the
  # account has no usage credits for) rather than a spent limit. Matched on the
  # API's error message: the headers of this refusal look exactly like an
  # exhausted account's.
  @request_refusals ~r/usage credits|long context|extra usage/i

  defp request_refused?(acc), do: Regex.match?(@request_refusals, error_message(acc) || "")

  # An API key's money is gone: its Console spend limit or its prepaid credit.
  # The API answers 400 invalid_request_error for both, e.g.
  #   "You have reached your specified API usage limits. You will regain access on 2026-12-01 at 00:00 UTC."
  #   "Your credit balance is too low to access the Anthropic API. ..."
  # Any other 400 is about the request and is relayed untouched.
  @spend_refusals ~r/credit balance|usage limits?|spend(?:ing)? limit|regain access/i
  @regain_at ~r/regain access on (\d{4})-(\d{2})-(\d{2})(?: at (\d{2}):(\d{2}))?/i

  defp spend_refused?(acc), do: Regex.match?(@spend_refusals, error_message(acc) || "")

  # The date the API names, else the key's next billing day (00:00 UTC), when
  # its monthly spend limit or allowance resets: that is the account's billing
  # day, not the 1st. Only a key whose billing day is not set (unknown) falls
  # back to the 1st of next month. A top-up before then needs the account
  # re-enabled in the app.
  defp spend_resumes_at(acc, auth_id) do
    with [_, y, mo, d | hm] <- Regex.run(@regain_at, error_message(acc) || ""),
         [h, mi] <- Enum.map(if(hm == [], do: ["0", "0"], else: hm), &String.to_integer/1),
         {:ok, date} <- Date.new(String.to_integer(y), String.to_integer(mo), String.to_integer(d)),
         {:ok, time} <- Time.new(h, mi, 0),
         {:ok, at} <- DateTime.new(date, time, "Etc/UTC") do
      at
    else
      _ ->
        # One read, on this rare path only: the lease does not carry it.
        case AnthropicAuths.get_auth(auth_id) do
          %{billing_day: day} when is_integer(day) ->
            AnthropicAuths.spend_retry_at(DateTime.utc_now(), day)

          _ ->
            today = Date.utc_today()
            DateTime.new!(today |> Date.end_of_month() |> Date.add(1), ~T[00:00:00], "Etc/UTC")
        end
    end
  end

  defp error_message(acc) do
    case Jason.decode(IO.iodata_to_binary(acc.chunks)) do
      {:ok, %{"error" => %{"message" => m}}} when is_binary(m) -> m
      _ -> nil
    end
  end

  defp refusal_note(acc, failed_over) do
    claim = Request.header(acc.headers, "anthropic-ratelimit-unified-representative-claim") || "-"
    why = if failed_over, do: "second account to refuse it", else: "named by the API"
    "#{why}; claim #{claim}; #{inspect(error_message(acc))}"
  end

  defp resets_at(headers) do
    with v when is_binary(v) <- Request.header(headers, "anthropic-ratelimit-unified-reset"),
         {secs, _} <- Integer.parse(v),
         {:ok, at} <- DateTime.from_unix(secs) do
      at
    else
      _ -> nil
    end
  end

  defp relay_held(acc, observe) do
    resp_headers = for {k, v} <- acc.headers, k not in @hop_by_hop, do: {k, v}
    raw = IO.iodata_to_binary(acc.chunks)

    conn =
      acc.conn
      |> merge_resp_headers(resp_headers)
      |> no_transform()
      |> send_resp(acc.status, raw)

    finish_observe(observe, acc)
    halt(conn)
  end

  defp no_pool_account(conn, reason, resume) do
    Logger.warning("[proxy] pooled request refused: no pool account (#{inspect(reason)})")
    # The seat's turn ends on this once Claude Code's retries run out: it gets
    # a continue when an account is leasable again.
    if resume && reason == :no_available_auth,
      do:
        AutoResume.Server.refused(
          resume,
          "cv-proxy: no pool account is available (:no_available_auth)"
        )

    conn
    |> api_error(
      429,
      "rate_limit_error",
      "cv-proxy: no pool account is available (#{inspect(reason)})"
    )
    |> halt()
  end

  # --- GLM models (Z.ai, OpenCode Go) -----------------------------------------
  #
  # A request for a GLM model goes to Z.ai or OpenCode Go with the user's
  # credential (ZaiKeys picks one that serves the model, by priority), and is
  # relayed as it streams back, as any other. What is GLM's own:
  #
  # - No pool. Credentials is never asked, so no Anthropic account is leased,
  #   recorded for the seat, cooled or failed over for a GLM request.
  # - The answers held are the providers': a 429 that says a credential is
  #   spent marks it and is retried on the user's next credential (any
  #   provider), or becomes the seat's clear refusal with the reset time; a
  #   401/403 says the upstream refused the CREDENTIAL, and reaches the seat as
  #   a 403 (`refuse/1`'s reason: a 401 sends Claude Code to refresh an OAuth
  #   token that is not at fault). OpenCode Go first gets one refresh and one
  #   retry (OpencodeGo.after_refusal/2). Any other Z.ai 429, a passing rate
  #   limit, is relayed for Claude Code to retry; OpenCode Go's are all read
  #   as spent for now (Proxy.OpencodeGo.spent/3, provisional). OpenCode Go's
  #   400, which names no cause, is tried once on the next credential
  #   (`go_invalid/6`).
  # - The observer gets the exchange as for Claude (mirroring, readiness), but
  #   not the upstream's `anthropic-ratelimit-*` headers, should it send any:
  #   the observer files those under the session's Anthropic account.
  # - Auto-resume still hears when a main-loop GLM stream starts and ends (a
  #   restart cuts it as it cuts a Claude stream), never `refused/2`: that
  #   incident waits for an Anthropic account, which a spent plan does not need.

  # Mistral (Proxy.Mistral): through the LiteLLM gateway beside the server,
  # which translates Anthropic Messages to Mistral and back. Its answers,
  # errors included, are relayed as they come; nothing is held or retried here.
  defp forward_mistral(conn, path, body, model, observe, resume) do
    observe = without_ratelimit(observe)

    case MistralRequest.upstream() do
      nil ->
        conn
        |> api_error(
          403,
          "permission_error",
          "cv-proxy: Mistral models go through the LiteLLM gateway, which this server has not been given (CV_LITELLM_URL, CV_LITELLM_KEY)"
        )
        |> halt()

      {url, key} ->
        headers = MistralRequest.upstream_headers(upstream_headers(conn), key)

        case relay(
               conn,
               upstream_url(conn, url, path),
               headers,
               MistralRequest.body(body, model),
               observe,
               [],
               resume
             ) do
          {:held, acc} -> relay_held(acc, observe)
          %Plug.Conn{} = conn -> conn
        end
    end
  end

  defp forward_glm(conn, user, seat, path, body, model, observe, resume) do
    observe = without_ratelimit(observe)

    req = %{
      user: user,
      seat: seat,
      path: path,
      body: body,
      model: model,
      observe: observe,
      resume: resume,
      # x-claudiverse-glm-provider: this seat uses only that provider ("vibe",
      # "mistral", "opencode-go", "zai") or that one credential (its label),
      # and is refused rather than moved to another (operator 2026-11-26:
      # "a glm-5.3-flash on specifically mistral").
      only: pin(conn.req_headers),
      # x-claudiverse-fleet (cv-spawn, a pooled seat with --fleet): its fleet
      # for the lease from the first request on (ZaiKeys.note_fleet/3).
      fleet_hint: Request.header(conn.req_headers, "x-claudiverse-fleet"),
      # Size-aware routing (Proxy.GlmRoutes): what this prompt is likely to
      # weigh, and which providers are known not to answer one that big.
      body_bytes: byte_size(body),
      size: %{est: GlmRoutes.estimate(seat, byte_size(body)), floors: GlmRoutes.floors()},
      # "Keep online, semi cheap" (SeatSettings, Proxy.KeepOnline): :glm while
      # GLM is being tried, :deepseek once a request has fallen to DeepSeek,
      # false for a seat without it (and for anything but a GLM model).
      keep_online: keep_online(user, seat, model)
    }

    ZaiKeys.note_fleet(user.id, req.seat, req.fleet_hint)

    case ZaiKeys.lease(user.id, model, req.only, req.size, req.seat) do
      {:ok, key} ->
        # The best GLM credential left is over its size limit: every one that
        # fits is spent. A keep-online seat compacts rather than tries it.
        if req.keep_online == :glm and GlmRoutes.too_big?(req.size.floors, key.provider, model, req.size.est),
          do: keep_online_too_big(conn, req),
          else: glm_attempt(conn, req, key, @zai_attempts)

      {:error, reason} when req.keep_online == :glm ->
        keep_online_no_glm(conn, req, reason)

      {:error, :no_key} when is_binary(req.only) -> glm_refused(conn, {:no_pinned_key, req.only}, observe)
      {:error, reason} -> glm_refused(conn, reason, observe)
    end
  end

  defp pin(headers) do
    case Request.header(headers, "x-claudiverse-glm-provider") do
      v when is_binary(v) -> if(String.trim(v) == "", do: nil, else: String.trim(v))
      _ -> nil
    end
  end

  # Mistral's hosted GLM/DeepSeek, through the LiteLLM gateway. A 429 (its
  # rate, or the Vibe plan's allowance) marks it and goes on to the next.
  # The Vibe credential: the OIDC session (Proxy.MistralVibe), whose requests
  # draw on the $300 allowance. Its refresh is serialized on the row.
  defp glm_attempt(conn, req, %{provider: "vibe"} = key, left), do: direct_attempt(conn, req, key, left)

  # A mistral credential with its own API key (2026-11-27): straight to
  # Mistral through the same translator as Vibe, not through LiteLLM.
  defp glm_attempt(conn, req, %{provider: "mistral", direct: true} = key, left), do: direct_attempt(conn, req, key, left)

  # Freebuff (Proxy.Freebuff): the shim on localhost, credentials per request.
  defp glm_attempt(conn, req, %{provider: "freebuff"} = key, left), do: freebuff_attempt(conn, req, key, left)

  # Numes (Proxy.Numes): OpenAI-compatible like Mistral, free models only.
  defp glm_attempt(conn, req, %{provider: "numes"} = key, left), do: direct_attempt(conn, req, key, left)

  # omniroute-free (Proxy.Omniroute): our OpenAI-compatible facade over free
  # providers, the same translation; its refusals are its own (omniroute_answer/5).
  defp glm_attempt(conn, req, %{provider: "omniroute"} = key, left), do: direct_attempt(conn, req, key, left)

  defp glm_attempt(conn, req, %{provider: "mistral"} = key, left) do
    case MistralRequest.upstream() do
      nil ->
        glm_refused(
          conn,
          {:key_refused, key, nil, "the LiteLLM gateway is not configured"},
          req.observe
        )

      {url, lkey} ->
        headers = MistralRequest.upstream_headers(upstream_headers(conn), lkey)
        body = Glm.rewrite_model(req.body, req.model, MistralRequest.hosted(req.model))

        case relay(
               conn,
               upstream_url(conn, url, req.path),
               headers,
               body,
               req.observe,
               [429],
               req.resume,
               glm_relay_opts(req, key)
             ) do
          {:no_first_byte, acc} ->
            glm_no_answer(acc, req, key, left)

          {:held, acc} ->
            raw = IO.iodata_to_binary(acc.chunks)
            {window, until} = GoRequest.spent(acc.headers, raw)

            Logger.warning(
              "[proxy] Mistral credential #{inspect(key.label)}: 429 (#{window}), left alone until #{until}: #{String.slice(raw, 0, 300)}"
            )

            glm_next(acc.conn, req, key, window, until, left)

          %Plug.Conn{} = conn ->
            conn
        end
    end
  end

  defp glm_attempt(conn, req, %{provider: "opencode-go"} = key, left) do
    case OpencodeGo.access(key) do
      {:ok, access} ->
        go_attempt(conn, req, key, access, left, false)

      {:error, why} ->
        Logger.warning("[proxy] OpenCode Go credential #{inspect(key.label)} unusable: #{why}")
        glm_refused(conn, {:key_refused, key, nil, why}, req.observe)
    end
  end

  defp glm_attempt(conn, req, key, left) do
    headers = Glm.upstream_headers(upstream_headers(conn), key.secret)
    body = Glm.body(req.body, req.model)

    case relay(
           conn,
           upstream_url(conn, Glm.upstream(), req.path),
           headers,
           body,
           req.observe,
           [401, 403, 429],
           req.resume,
           glm_relay_opts(req, key)
         ) do
      {:no_first_byte, acc} ->
        glm_no_answer(acc, req, key, left)

      {:held, %{status: 429} = acc} ->
        raw = IO.iodata_to_binary(acc.chunks)

        case Glm.plan_spent(raw) do
          {:spent, window, resets_at} ->
            Logger.warning(
              "[proxy] Z.ai key #{inspect(key.label)}: plan spent (#{window || "?"}) until #{resets_at || "unknown"}"
            )

            glm_next(acc.conn, req, key, window, resets_at, left)

          nil ->
            if Glm.rate_limited?(raw), do: glm_rate_limited(acc, req, key, left), else: relay_held(acc, req.observe)
        end

      {:held, acc} ->
        # Z.ai's own words go along (a 403 may be about the model, not the
        # key), with the key scrubbed should it ever echo one.
        why = refusal_words(acc, key.secret)
        Logger.warning("[proxy] Z.ai refused key #{inspect(key.label)} (#{acc.status}): #{why}")

        glm_refused(acc.conn, {:key_refused, key, acc.status, why}, req.observe)

      %Plug.Conn{} = conn ->
        conn
    end
  end

  # Mistral asked directly (Proxy.MistralVibe translates both ways): a Vibe
  # credential's signed-in session, or a mistral credential's own API key.
  # Numes and omniroute-free the same way (the same translation), whose
  # refusals are their own (numes_answer/5, omniroute_answer/5).
  defp direct_attempt(conn, req, key, left) do
    kind =
      case key.provider do
        "vibe" -> "Vibe"
        "numes" -> "Numes"
        "omniroute" -> "omniroute-free"
        _ -> "Mistral"
      end

    ask =
      case key.provider do
        "numes" -> &Numes.ask/3
        "omniroute" -> &Omniroute.ask/3
        _ -> &MistralVibe.ask/3
      end
    # Asked whole, not streamed: the first byte IS the answer, so it is timed
    # but never cut short (no first-byte deadline here). Each exchange is
    # timed from its own start: a hold is not Mistral's latency.
    report_from = fn info, started -> record_glm(req, key, Map.put(info, :ttfb_ms, System.monotonic_time(:millisecond) - started)) end
    held_before = req[:mistral_held_ms] || 0
    {result, started, held_ms} = ask_holding(ask, key, req, report_from, 1, held_before)
    report = &report_from.(&1, started)
    req = Map.put(req, :mistral_held_ms, held_ms)
    held = if held_ms > held_before, do: ", after holding #{secs(held_ms - held_before)} s for its short rate limit", else: ""

    case result do
      {:ok, %{status: 200, headers: hs, body: raw}} ->
        # Mistral was asked without streaming; a streaming seat gets the
        # finished answer as server-sent events (MistralVibe.sse/1).
        case Jason.decode(raw) do
          {:ok, mistral} ->
            answer = MistralVibe.answer(mistral, req.model)
            u = answer["usage"] || %{}
            report.(%{kind: :ok, status: 200, usage: u, prompt_tokens: (u["input_tokens"] || 0) + (u["cache_read_input_tokens"] || 0)})
            # Which free provider omniroute-free routed to: in the log only
            # (no column for it), so a misbehaving one can be found.
            via = if key.provider == "omniroute", do: ", via #{(hs || %{})["x-omniroute-provider"] || "?"}", else: ""

            Logger.info(
              "[proxy] #{kind} credential #{inspect(key.label)} served #{req.model}: " <>
                "#{answer["usage"]["input_tokens"]} in, #{answer["usage"]["cache_read_input_tokens"]} cached, #{answer["usage"]["output_tokens"]} out, #{answer["stop_reason"]}#{held}#{via}"
            )

            {type, out} =
              if MistralVibe.wants_stream?(req.body),
                do: {"text/event-stream", IO.iodata_to_binary(MistralVibe.sse(answer))},
                else: {"application/json", Jason.encode!(answer)}

            # The observer hears the answer as for every other upstream: it
            # counted the request in flight, and only this ends it. Without it
            # (until 2026-11-26) a seat Vibe answered read busy for good.
            finish_observe(req.observe, %{status: 200, headers: [{"content-type", type}], chunks: out, aborted: false})

            conn
            |> put_resp_content_type(type)
            |> send_resp(200, out)
            |> halt()

          {:error, _} ->
            # About this answer, not the credential: the next one answers.
            vibe_skip(conn, req, key, "its 200 answer was not JSON", left)
        end

      {:ok, %{status: s, body: raw} = answer} when key.provider == "numes" ->
        report.(%{kind: :error, status: s, error: raw |> to_string() |> String.slice(0, 200)})
        numes_answer(conn, req, key, answer, left)

      {:ok, %{status: s, body: raw} = answer} when key.provider == "omniroute" ->
        report.(%{kind: :error, status: s, error: raw |> to_string() |> String.replace(key.secret, "<key>") |> String.slice(0, 200)})
        omniroute_answer(conn, req, key, answer, left)

      {:ok, %{status: s, body: raw} = answer} ->
        short? = s == 429 and MistralVibe.rate_limited?(raw)
        held_words = if held_ms > 0, do: "short rate limit, held #{secs(held_ms)} s: ", else: ""
        report.(%{kind: :error, status: s, error: String.slice(held_words <> to_string(raw), 0, 200)})
        why = "mistral #{s}: #{raw |> to_string() |> String.slice(0, 1000)}"
        Logger.warning("[proxy] #{kind} credential #{inspect(key.label)}: #{why}#{held}")
        # A seat must never see a Vibe problem: the next credential answers.
        # 401 (dead session), 402 (allowance spent) and 429 (rate) are about
        # the credential: it is left alone for a while (glm_next). Anything
        # else (a 400/422 about THIS request's shape, a 5xx) is not: it skips
        # the credential for this request only (other_than), or one odd
        # request would take Vibe away from every seat for an hour (MEASURED
        # 2026-11-26: a 422 did exactly that).
        # How long: a 402 until the allowance's reset (the poller's "vibe"
        # window names it; unknown here, so the default hour); a 429 as long
        # as Mistral's retry-after says, else a minute (a per-minute rate
        # must not send an hour of traffic elsewhere); a 401 five minutes,
        # since the session's id token lives ~15 min and the next lease
        # refreshes it (until 2026-11-26 all three benched it for an hour).
        # Mistral's SHORT rate limit is held through first (ask_holding/6);
        # one that outlasted the hold marks it only seconds ("rate"), so
        # other seats' requests are not sent elsewhere for a minute.
        now = DateTime.utc_now()

        case s do
          # Its allowance is spent: the Vibe one, or an API key's $30 ("month").
          402 ->
            glm_next(conn, req, key, if(key.provider == "vibe", do: "vibe", else: "month"), nil, left)

          429 when short? ->
            cap = Application.get_env(:claudiverse_server, :mistral_rate_mark_s, @mistral_rate_mark_s)
            until = DateTime.add(now, min(retry_after_s(answer[:headers], cap), cap), :second)
            glm_next(conn, req, key, "rate", until, left, %{held_s: secs(held_ms)})

          429 ->
            glm_next(conn, req, key, nil, DateTime.add(now, retry_after_s(answer[:headers], 60), :second), left)
          401 -> glm_next(conn, req, key, nil, DateTime.add(now, 300, :second), left)
          _ -> vibe_skip(conn, req, key, why, left)
        end

      {:error, why} ->
        report.(%{kind: :error, status: nil})
        Logger.warning("[proxy] #{kind} credential #{inspect(key.label)} unusable: #{why}")
        vibe_skip(conn, req, key, why, left)
    end
  end

  # Asks `key`, holding through Mistral's SHORT rate limit (429 rate_limited,
  # code 1300: the account's tokens per minute or requests per second, not a
  # spent allowance; MistralVibe.rate_limited?/1). MEASURED 2026-12-07:
  # marking the credential for a minute on it refused every other seat's
  # request on it too, and Claude Code ends a turn on that refusal; Mistral
  # usually takes the same request again within seconds. So the request
  # waits (Retry-After when Mistral gives one, else 2, 4, 8 ... s, with
  # jitter so held requests do not return together) and is sent again to the
  # SAME credential, which stays unmarked meanwhile. `held_ms` counts across
  # the request's credentials: one request is held @mistral_rate_hold_ms at
  # most. Each held 429 is reported like any other upstream answer. Numes is
  # not held (numes_answer/5). {result, started, held_ms}: the last answer,
  # when its exchange began, the hold so far.
  defp ask_holding(ask, key, req, report_from, attempt, held_ms) do
    started = System.monotonic_time(:millisecond)
    result = ask.(key, req.body, req.model)

    with true <- key.provider in ["vibe", "mistral"],
         {:ok, %{status: 429, body: raw} = answer} <- result,
         true <- MistralVibe.rate_limited?(raw),
         {:ok, wait} <- hold_wait(answer[:headers], attempt, held_ms) do
      hs = answer[:headers] || %{}
      limits = for {k, v} <- hs, String.contains?(k, "ratelimit"), do: "#{k}=#{v}"

      Logger.info(
        "[proxy] Mistral short rate limit on #{inspect(key.label)} (attempt #{attempt}): holding #{wait} ms, " <>
          "retry-after #{inspect(hs["retry-after"])}#{if limits != [], do: ", " <> Enum.join(limits, " ")}"
      )

      report_from.(%{kind: :error, status: 429, error: String.slice("short rate limit, held #{wait} ms (attempt #{attempt}): " <> to_string(raw), 0, 200)}, started)
      Process.sleep(wait)
      ask_holding(ask, key, req, report_from, attempt + 1, held_ms + wait)
    else
      _ -> {result, started, held_ms}
    end
  end

  # How long to hold before the next try, or :error once the request's hold
  # is used up (or Mistral's own Retry-After outlasts what is left of it).
  defp hold_wait(headers, attempt, held_ms) do
    left = Application.get_env(:claudiverse_server, :mistral_rate_hold_ms, @mistral_rate_hold_ms) - held_ms
    first = Application.get_env(:claudiverse_server, :mistral_rate_backoff_ms, @mistral_rate_backoff_ms)

    backoff = first * 2 ** (attempt - 1)

    # A Retry-After of 0 (or none) takes the backoff: a wait of 0 would never
    # use the budget up and would resend to Mistral in a tight loop.
    case retry_after_s(headers, nil) do
      _ when left <= 0 -> :error
      s when is_number(s) and s * 1000 > left -> :error
      s when is_number(s) and s > 0 -> {:ok, min(jitter(s * 1000), left)}
      _ -> {:ok, min(jitter(backoff), left)}
    end
  end

  # Up to a tenth more, never less (a Retry-After is a floor).
  defp jitter(ms), do: ms + :rand.uniform(max(div(ms, 10), 1)) - 1

  defp secs(ms), do: Float.round(ms / 1000, 1)

  # Numes answered other than 200. Its free pool's overload (429
  # provider_overloaded, or rate_limited with a Retry-After: Numes.busy/3) is
  # about the moment, not the credential: this request goes to the next
  # credential and Numes is NOT marked, so the next request tries it again
  # (measured 2026-12-07: 3 of 5 tries 20 s apart got through). With nothing
  # after it the seat gets a 429 with a retry-after, which Claude Code waits
  # out by itself. Any other 429 benches it as Retry-After says, at most a
  # minute; a refused key (401/403, e.g. verified_email_required) or 402 an
  # hour; anything else (a 400 about this request, a 5xx) skips it for this
  # request only.
  defp numes_answer(conn, req, key, %{status: s, body: raw} = answer, left) do
    why = "numes #{s}: #{raw |> to_string() |> String.replace(key.secret, "<key>") |> String.slice(0, 1000)}"
    now = DateTime.utc_now()

    case Numes.busy(s, answer[:headers], raw) do
      {:busy, kind} ->
        retry = retry_after_s(answer[:headers], 5)

        case left > 1 && ZaiKeys.other_than(req.user.id, key.id, req.model, req.only, req.size, req.seat) do
          {:ok, next} ->
            Logger.info("[proxy] Numes credential #{inspect(key.label)}: free pool busy (#{kind}); this request goes to #{inspect(next.label)}")
            glm_attempt(conn, req, next, left - 1)

          _ ->
            Logger.warning("[proxy] Numes credential #{inspect(key.label)}: free pool busy (#{kind}); nothing else can take the request")

            glm_refused(
              conn,
              {:spent, %{label: key.label, provider: "numes", window: "rate", resets_at: DateTime.add(now, retry, :second)}},
              req.observe
            )
        end

      nil ->
        Logger.warning("[proxy] Numes credential #{inspect(key.label)}: #{why}")

        case s do
          429 -> glm_next(conn, req, key, "rate", DateTime.add(now, min(retry_after_s(answer[:headers], 60), 60), :second), left)
          s when s in [401, 402, 403] -> glm_next(conn, req, key, "key", nil, left)
          _ -> vibe_skip(conn, req, key, why, left)
        end
    end
  end

  # omniroute-free answered other than 200. A 429 (all_providers_spent in
  # particular) is the service saying every free provider of the model is
  # spent or overloaded, with a Retry-After to the EARLIEST real reset, which
  # can be a daily wall hours away: the credential is marked until then
  # (uncapped; 60 s without one), "rate" under an hour, else "day", and the
  # request goes on. A refused key (401/403) is benched an hour. A 404 (the
  # model not served), a 5xx or any other answer is about this request or
  # the moment: skipped for this request only, not marked.
  defp omniroute_answer(conn, req, key, %{status: s, body: raw} = answer, left) do
    why = "omniroute #{s}: #{raw |> to_string() |> String.replace(key.secret, "<key>") |> String.slice(0, 1000)}"
    Logger.warning("[proxy] omniroute-free credential #{inspect(key.label)}: #{why}")

    case s do
      429 ->
        retry = Omniroute.retry_after_s(answer[:headers], 60)
        glm_next(conn, req, key, Omniroute.window(retry), DateTime.add(DateTime.utc_now(), retry, :second), left)

      s when s in [401, 403] ->
        glm_next(conn, req, key, "key", nil, left)

      _ ->
        vibe_skip(conn, req, key, why, left)
    end
  end

  # Freebuff (Proxy.Freebuff): the seat's request through the freebuff shim,
  # the account bundle on x-fb-creds. The shim answers Anthropic Messages
  # (streaming when the request streamed), so the answer is relayed to the seat
  # as it comes; a 403 prompt_policy_refused is a STRIKE on the account (never
  # a passing condition): the credential is spent for the day and the next one
  # answers this request.
  defp freebuff_attempt(conn, req, key, left) do
    now = DateTime.utc_now()
    started = System.monotonic_time(:millisecond)
    result = Freebuff.ask(key, req.body, req.model)
    # Every exchange goes to the usage record like the other GLM/DeepSeek
    # providers' (until 2026-12-08 freebuff wrote none, so its use was invisible).
    report = fn info -> record_glm(req, key, Map.put(info, :ttfb_ms, System.monotonic_time(:millisecond) - started)) end

    case result do
      {:ok, %{status: 200} = answer} ->
        {type, out} =
          case answer[:headers]["content-type"] || answer["content-type"] do
            "text/event-stream" <> _ -> {"text/event-stream", answer.body}
            _ -> {"application/json", answer.body}
          end

        {u, stop} = Freebuff.usage(out, type)

        report.(%{
          kind: :ok,
          status: 200,
          usage: u,
          stop_reason: stop,
          prompt_tokens: (u["input_tokens"] || 0) + (u["cache_read_input_tokens"] || 0)
        })

        finish_observe(req.observe, %{status: 200, headers: [{"content-type", type}], chunks: out, aborted: false})

        Logger.info("[proxy] Freebuff credential #{inspect(key.label)} served #{req.model}")

        conn
        |> put_resp_content_type(type)
        |> send_resp(200, out)
        |> halt()

      {:ok, %{status: 403, body: raw}} ->
        report.(%{kind: :error, status: 403, error: raw |> to_string() |> String.slice(0, 200)})

        if Freebuff.strike?(403, raw) do
          Logger.warning("[proxy] Freebuff credential #{inspect(key.label)}: prompt-policy strike (day ceiling); spent until midnight")

          glm_next(
            conn,
            req,
            key,
            "day",
            DateTime.new!(Date.add(Date.utc_today(), 1), ~T[00:00:00]),
            left
          )
        else
          Logger.warning("[proxy] Freebuff credential #{inspect(key.label)}: 403, not a strike")

          glm_next(conn, req, key, "key", nil, left)
        end

      {:ok, %{status: s, body: raw}} ->
        why = raw |> to_string() |> String.replace(key.secret, "<bundle>") |> String.slice(0, 200)
        report.(%{kind: :error, status: s, error: why})
        Logger.warning("[proxy] Freebuff credential #{inspect(key.label)}: #{s}: #{why}")

        case s do
          429 -> glm_next(conn, req, key, "rate", DateTime.add(now, 60, :second), left)
          s when s in [401, 402] -> glm_next(conn, req, key, "key", nil, left)
          410 -> glm_next(conn, req, key, "day", DateTime.new!(Date.add(Date.utc_today(), 1), ~T[00:00:00]), left)
          _ -> vibe_skip(conn, req, key, "freebuff #{s}", left)
        end

      {:error, why} ->
        report.(%{kind: :error, status: nil, error: "freebuff unreachable: " <> String.slice(why, 0, 150)})
        Logger.warning("[proxy] Freebuff credential #{inspect(key.label)}: #{inspect(String.slice(why, 0, 200))}")
        vibe_skip(conn, req, key, "freebuff unreachable: #{String.slice(why, 0, 100)}", left)
    end
  end

  # One exchange with OpenCode Go on `access`. `refreshed`: this request
  # already refreshed the credential once after a refusal.
  defp go_attempt(conn, req, key, access, left, refreshed) do
    session = req[:go_session] || GoRequest.session(conn.req_headers, req.user.id, req.seat)
    headers = GoRequest.upstream_headers(upstream_headers(conn), access, session)
    body = GoRequest.body(req.body, req.model)

    case relay(
           conn,
           upstream_url(conn, GoRequest.upstream(), req.path),
           headers,
           body,
           req.observe,
           [400, 401, 402, 403, 429],
           req.resume,
           glm_relay_opts(req, key)
         ) do
      {:no_first_byte, acc} ->
        glm_no_answer(acc, req, key, left)

      # Billing mode: the account's OpenCode credits are used up.
      {:held, %{status: 402} = acc} ->
        Logger.warning(
          "[proxy] OpenCode credits used up on #{inspect(key.label)} (402): #{refusal_words(acc, access)}"
        )

        glm_next(acc.conn, req, key, "balance", nil, left)

      {:held, %{status: 400} = acc} ->
        go_invalid(acc, req, key, access, body, left, refreshed)

      {:held, %{status: 429} = acc} ->
        raw = acc.chunks |> IO.iodata_to_binary() |> String.replace(access, "<token>")
        {window, until} = GoRequest.spent(acc.headers, raw)

        Logger.warning(
          "[proxy] OpenCode Go credential #{inspect(key.label)}: 429 (#{window}), left alone until #{until}: #{String.slice(raw, 0, 300)}"
        )

        glm_next(acc.conn, req, key, window, until, left)

      {:held, acc} when not refreshed ->
        Logger.warning(
          "[proxy] OpenCode Go refused credential #{inspect(key.label)} (#{acc.status}); refreshing it once"
        )

        case OpencodeGo.after_refusal(key, access) do
          {:ok, fresh} ->
            go_attempt(acc.conn, req, key, fresh, left, true)

          {:error, why} ->
            glm_refused(
              acc.conn,
              {:key_refused, key, acc.status, refusal_words(acc, access) <> "; refresh: " <> why},
              req.observe
            )
        end

      {:held, acc} ->
        why = refusal_words(acc, access)

        Logger.warning(
          "[proxy] OpenCode Go refused credential #{inspect(key.label)} (#{acc.status}) after a refresh: #{why}"
        )

        glm_refused(acc.conn, {:key_refused, key, acc.status, why}, req.observe)

      %Plug.Conn{} = conn ->
        conn
    end
  end

  # OpenCode Go answered 400 "[invalid_request] the request is invalid", which
  # names no cause. MEASURED 2026-11-19 (oneplus-6-ghost-glm): a conversation
  # at ~537k tokens (Claude Code's own pre-compact count), with nothing
  # unusual in what it last added, drew it on every request for seven hours,
  # one /compact included; a later /compact of the same conversation passed
  # first time. oneplus-6-ghost-2 failed the same way at 517k-572k on
  # 2026-11-18. Claude Code compacts only on Anthropic's own "prompt is too
  # long", so such a seat does not recover by itself. OpenCode's own tracker (anomalyco/opencode
  # #50761, #50446) reports why: the Go gateway routes a session to one of
  # several upstreams whose real context limits differ (~148k to ~1M), and
  # answers one that is too long with this 400; the same bytes may pass on
  # another route. So the request goes once more to OpenCode Go under a new
  # x-opencode-session (another route), then once to the user's next
  # credential (not marked spent: the 400 is about this request); with
  # neither, the seat gets OpenCode's 400 as it came. The body's size is
  # logged.
  defp go_invalid(acc, req, key, access, body, left, refreshed) do
    why = refusal_words(acc, access)
    size = IO.iodata_length(body)

    if req[:go_session] == nil do
      session =
        (GoRequest.session(acc.conn.req_headers, req.user.id, req.seat) || "cv") <>
          "-r" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

      Logger.warning(
        "[proxy] OpenCode Go 400 on #{inspect(key.label)} (#{size} bytes): #{why}; retrying on another route"
      )

      go_attempt(acc.conn, Map.put(req, :go_session, session), key, access, left, refreshed)
    else
      go_next_credential(acc, req, key, why, size, left)
    end
  end

  # Not another OpenCode Go account: the 400 is about the request on OpenCode's
  # routes, and every Go account shares them. MEASURED 2026-11-24
  # (oneplus-6-ghost-glm's /compact): with two Go credentials the request went
  # Go → Go → Go until its tries ran out, and Mistral and the Z.ai balance
  # after them were never asked.
  defp go_next_credential(acc, req, key, why, size, left) do
    case left > 1 && ZaiKeys.other_provider(req.user.id, "opencode-go", req.model, req.only, req.size, req.seat) do
      {:ok, next} ->
        Logger.warning(
          "[proxy] OpenCode Go 400 again on #{inspect(key.label)} (#{size} bytes): #{why}; trying #{inspect(next.label)}"
        )

        glm_attempt(acc.conn, req, next, left - 1)

      _ ->
        Logger.warning(
          "[proxy] OpenCode Go 400 again on #{inspect(key.label)} (#{size} bytes): #{why}; no other credential, relayed"
        )

        relay_held(acc, req.observe)
    end
  end

  # Seconds from a Retry-After header (seconds form), else `default`; at
  # least 1, at most an hour.
  defp retry_after_s(%{} = headers, default) do
    case Integer.parse(to_string(headers["retry-after"] || "")) do
      {n, _} when n > 0 -> min(n, 3600)
      _ -> default
    end
  end

  defp retry_after_s(_, default), do: default

  # The Vibe credential could not take THIS request: the next credential
  # answers it, and Vibe is not marked (it may well take the next request).
  defp vibe_skip(conn, req, key, why, left) do
    case left > 1 && ZaiKeys.other_than(req.user.id, key.id, req.model, req.only, req.size, req.seat) do
      {:ok, next} -> glm_attempt(conn, req, next, left - 1)
      _ -> glm_refused(conn, {:key_refused, key, nil, why}, req.observe)
    end
  end

  # Z.ai turned this request away for its request RATE (1302), not a spent
  # plan: only this request goes on to the next credential, and `key` is not
  # marked, so the next request tries it first again. With no other
  # credential the 429 reaches the seat as it came, and Claude Code retries.
  # Operator 2026-12-03 ("you can fix the rate limit issue"): all GLM on one
  # coding-plan key turned 37% of glm-5.4 requests into 1302s in bursts.
  defp glm_rate_limited(acc, req, key, left) do
    case left > 1 && ZaiKeys.other_than(req.user.id, key.id, req.model, req.only, req.size, req.seat) do
      {:ok, next} ->
        Logger.info("[proxy] Z.ai credential #{inspect(key.label)} rate-limited a #{req.model} request (1302); this one goes to #{inspect(next.label)}")
        glm_attempt(acc.conn, req, next, left - 1)

      _ ->
        relay_held(acc, req.observe)
    end
  end

  # `key` is spent: mark it and go on with the next credential, if this
  # request may try another. `extra` goes into what the seat is told when
  # none can (held_s: Mistral's short rate limit, held that long).
  defp glm_next(conn, req, key, window, resets_at, left, extra \\ %{}) do
    case ZaiKeys.spent(req.user.id, key.id, window, resets_at, req.model, req.only, req.size, req.seat) do
      {:ok, next} when left > 1 ->
        glm_attempt(conn, req, next, left - 1)

      {:ok, _} ->
        glm_refused(
          conn,
          {:spent,
           Map.merge(extra, %{label: key.label, provider: key.provider, window: window, resets_at: resets_at})},
          req.observe
        )

      {:error, reason} when req.keep_online != false ->
        keep_online_no_glm(conn, req, reason)

      # Nothing left, and `key` is back first: the seat hears this request's
      # story too (how long it was held).
      {:error, {:spent, %{label: label} = spent}} when label == key.label ->
        glm_refused(conn, {:spent, Map.merge(extra, spent)}, req.observe)

      {:error, reason} ->
        glm_refused(conn, reason, req.observe)
    end
  end

  # The upstream's own words, short, with the credential scrubbed should it
  # ever echo one.
  defp refusal_words(acc, secret),
    do: (error_message(acc) || "") |> String.replace(secret, "<key>") |> String.slice(0, 300)

  # What every GLM/DeepSeek relay is given: the first-byte deadline for this
  # prompt's size, and a report of how the exchange went (Proxy.GlmRoutes).
  defp glm_relay_opts(req, key),
    do: [first_byte_ms: GlmRoutes.first_byte_ms(req.size.est), on_done: &record_glm(req, key, &1)]

  defp record_glm(req, key, info) do
    outcome =
      case info do
        %{kind: :no_first_byte} -> "no_first_byte"
        # OpenCode Go's opaque 400: a prompt too long for its route.
        %{kind: :held, status: 400} when key.provider == "opencode-go" -> "invalid"
        %{kind: :ok} -> "ok"
        %{kind: :aborted} -> "aborted"
        _ -> "error"
      end

    GlmRoutes.record(%{
      provider: key.provider,
      label: key.label,
      model: req.model,
      seat: req.seat,
      est_tokens: req.size.est,
      prompt_tokens: info[:prompt_tokens],
      body_bytes: req.body_bytes,
      outcome: outcome,
      status: info[:status],
      ttfb_ms: info[:ttfb_ms] || info[:waited_ms]
    })

    if Request.generation?(Request.endpoint(req.path)) do
      UsageStats.record(%{
        user_id: req.user.id,
        seat: req.seat,
        provider: key.provider,
        account: key.label,
        # The model that answered: Z.ai is sent its alias (glm-5.3 as glm-5.4).
        model:
          if(key.provider == "zai", do: Glm.zai_model(req.model), else: ClaudiverseServer.Zai.base_model(req.model)),
        usage: info[:usage],
        status: if(outcome == "no_first_byte", do: nil, else: info[:status]),
        error: if(outcome == "no_first_byte", do: "no first byte", else: info[:error]),
        stop_reason: info[:stop_reason]
      })
    end
  end

  # Nothing came back from `key`'s provider within the first-byte deadline:
  # the next credential is asked, `key` is not marked spent (it answers other,
  # smaller prompts). OpenCode Go's accounts share its routes, so the next is
  # another provider's. None left: the seat hears why, as an overload Claude
  # Code retries.
  defp glm_no_answer(acc, req, key, left) do
    secs = div(GlmRoutes.first_byte_ms(req.size.est), 1000)

    next =
      left > 1 &&
        if(key.provider == "opencode-go",
          do: ZaiKeys.other_provider(req.user.id, "opencode-go", req.model, req.only, req.size, req.seat),
          else: ZaiKeys.other_than(req.user.id, key.id, req.model, req.only, req.size, req.seat)
        )

    case next do
      {:ok, next} ->
        Logger.warning(
          "[proxy] #{key.provider} credential #{inspect(key.label)} sent nothing in #{secs}s for a ~#{div(req.size.est, 1000)}k-token #{req.model} prompt; trying #{inspect(next.label)}"
        )

        glm_attempt(acc.conn, req, next, left - 1)

      _ when req.keep_online == :glm ->
        keep_online_too_big(acc.conn, req)

      _ when req.keep_online == :deepseek ->
        keep_online_no_glm(acc.conn, req, :no_answer)

      _ ->
        Logger.warning(
          "[proxy] #{key.provider} credential #{inspect(key.label)} sent nothing in #{secs}s for a ~#{div(req.size.est, 1000)}k-token #{req.model} prompt; no other credential"
        )

        acc.conn
        |> api_error(
          503,
          "overloaded_error",
          "cv-proxy: #{key.provider} (credential #{inspect(key.label)}) sent no answer within #{secs}s for this ~#{div(req.size.est, 1000)}k-token prompt, and no other credential can take it. A /compact makes it smaller."
        )
        |> halt()
    end
  end

  # --- keep online, semi cheap (Proxy.KeepOnline) ------------------------------

  defp keep_online(user, seat, model) do
    if is_binary(model) and String.starts_with?(model, "glm-") and SeatSettings.keep_online?(user.id, seat),
      do: :glm,
      else: false
  rescue
    _ -> false
  end

  # Too big for every GLM route: the compaction itself, or a turn the seat was
  # already told is too long, goes to DeepSeek; any other turn is told it is
  # too long, so Claude Code compacts.
  defp keep_online_too_big(conn, req) do
    if KeepOnline.compaction?(conn.req_headers, req.body) or GlmRoutes.told_too_long?(req.seat) do
      keep_online_deepseek(conn, req)
    else
      GlmRoutes.note_too_long(req.seat)
      base = ClaudiverseServer.Zai.base_model(req.model)
      limits = for {{_p, m}, floor} <- req.size.floors, m == base, do: floor
      max = Enum.max(limits, fn -> max(req.size.est - 1, 1) end)

      Logger.warning(
        "[keep-online] #{req.seat}: ~#{div(req.size.est, 1000)}k tokens is past every GLM route's limit; telling it to compact (its compaction goes to DeepSeek)"
      )

      conn |> api_error(400, "invalid_request_error", KeepOnline.too_long_message(req.size.est, max)) |> halt()
    end
  end

  defp keep_online_deepseek(conn, req) do
    ds = KeepOnline.deepseek()
    dreq = %{req | model: ds, body: Glm.rewrite_model(req.body, req.model, ds), keep_online: :deepseek}

    case ZaiKeys.lease(req.user.id, ds, nil, dreq.size, req.seat) do
      {:ok, key} ->
        Logger.warning(
          "[keep-online] #{req.seat}: ~#{div(req.size.est, 1000)}k-token #{if KeepOnline.compaction?(conn.req_headers, req.body), do: "compaction", else: "turn"} on #{ds} (#{key.label}) instead of #{req.model}"
        )

        glm_attempt(conn, dreq, key, @zai_attempts)

      {:error, reason} ->
        keep_online_no_glm(conn, req, reason)
    end
  end

  # No GLM credential left (or DeepSeek gone too): the Sonnet fallback (KeepOnline.sonnet/0) on the pool.
  # Should Sonnet refuse the converted request (a 400, held: the seat has seen
  # nothing yet), DeepSeek answers it instead; that refusal is in the usage
  # statistics with Anthropic's words, which is how the conversion is judged.
  defp keep_online_no_glm(conn, %{sonnet_refused: true} = req, reason), do: glm_refused(conn, reason, req.observe)

  defp keep_online_no_glm(conn, req, reason) do
    case KeepOnline.sonnet_body(req.body) do
      nil ->
        glm_refused(conn, reason, req.observe)

      body ->
        Logger.warning(
          "[keep-online] #{req.seat}: no GLM route (#{keep_online_why(reason)}); #{KeepOnline.sonnet()} on the Anthropic pool"
        )

        conn =
          assign(conn, :keep_online_refused, fn c, why ->
            Logger.warning("[keep-online] #{req.seat}: #{KeepOnline.sonnet()} refused the request (#{why}); trying #{KeepOnline.deepseek()}")
            keep_online_deepseek(c, Map.put(req, :sonnet_refused, true))
          end)

        forward_pooled(conn, req.path, body, req.observe, req.seat, req.resume)
    end
  end

  defp keep_online_why({:spent, %{label: l, window: w}}), do: "#{l} #{w} spent"
  defp keep_online_why(other), do: inspect(other)

  # Refused here, in the API's shape, and shown to the observer as an answer
  # would be: the seat's mirror says why, and its readiness settles.
  defp glm_refused(conn, reason, observe) do
    {status, type, message, extra} =
      case reason do
        {:spent, %{label: label, window: window, resets_at: resets_at} = spent} ->
          # Retrying cannot help before the reset; Claude Code's API client
          # reads this header (live check pending, docs/reference/server/glm-models.md).
          message =
            case spent[:provider] do
              "opencode-go" -> GoRequest.spent_message(label, window, resets_at)
              # A Vibe credential is Mistral too; it read "the Z.ai Coding Plan".
              p when p in ["mistral", "vibe"] -> MistralRequest.spent_message(label, window, resets_at, spent[:held_s])
              "numes" -> Numes.spent_message(label, window, resets_at)
              "omniroute" -> Omniroute.spent_message(label, window, resets_at)
              _ -> Glm.spent_message(label, window, resets_at)
            end

          # A passing rate limit (OpenCode Go's per-minute one) is Claude Code's
          # to wait out and retry by itself; a spent allowance is not.
          extra =
            if window == "rate",
              do: [
                {"retry-after",
                 Integer.to_string(
                   max(1, DateTime.diff(resets_at || DateTime.utc_now(), DateTime.utc_now()))
                 )}
              ],
              else: [{"x-should-retry", "false"}]

          {429, "rate_limit_error", message, extra}

        {:key_refused, %{provider: "opencode-go", label: label}, upstream_status, why} ->
          answered =
            if upstream_status,
              do:
                "OpenCode Go refused the request on credential #{inspect(label)} (#{upstream_status}: #{why})",
              else: "OpenCode Go credential #{inspect(label)} cannot be used (#{why})"

          {403, "permission_error", "cv-proxy: #{answered}; check it in the app", []}

        # Vibe could not take THIS request and nothing after it could (a seat
        # pinned to it, or the last credential): about the request, so a 400
        # Claude Code shows as it is, not a 403 it reads as "authenticate".
        {:key_refused, %{provider: p, label: label}, _upstream_status, "mistral 4" <> _ = why} when p in ["vibe", "mistral"] ->
          {400, "invalid_request_error",
           "cv-proxy: Mistral (Vibe credential #{inspect(label)}) could not take this request (#{why})", []}

        {:key_refused, %{provider: "vibe", label: label}, _upstream_status, why} ->
          {503, "overloaded_error",
           "cv-proxy: Mistral (Vibe credential #{inspect(label)}) cannot be used right now (#{why})", []}

        {:key_refused, %{provider: "numes", label: label}, _upstream_status, "numes 4" <> _ = why} ->
          {400, "invalid_request_error",
           "cv-proxy: Numes (credential #{inspect(label)}) could not take this request (#{why})", []}

        {:key_refused, %{provider: "numes", label: label}, _upstream_status, why} ->
          {503, "overloaded_error", "cv-proxy: Numes credential #{inspect(label)} cannot be used right now (#{why})", []}

        {:key_refused, %{provider: "omniroute", label: label}, _upstream_status, "omniroute 4" <> _ = why} ->
          {400, "invalid_request_error",
           "cv-proxy: omniroute-free (credential #{inspect(label)}) could not take this request (#{why})", []}

        {:key_refused, %{provider: "omniroute", label: label}, _upstream_status, why} ->
          {503, "overloaded_error", "cv-proxy: omniroute-free credential #{inspect(label)} cannot be used right now (#{why})", []}

        {:key_refused, %{provider: "mistral", label: label}, _upstream_status, why} ->
          {403, "permission_error",
           "cv-proxy: Mistral credential #{inspect(label)} cannot be used (#{why})", []}

        {:key_refused, %{label: label}, upstream_status, why} ->
          {403, "permission_error",
           "cv-proxy: Z.ai refused the request on Coding Plan key #{inspect(label)} (#{upstream_status}: #{why}); check the key in the app",
           []}

        {:no_pinned_key, only} ->
          {403, "permission_error",
           "cv-proxy: this seat is pinned to GLM provider #{inspect(only)} (x-claudiverse-glm-provider), and no credential of that provider or label serves this model; nothing else is tried",
           []}

        :no_key ->
          {403, "permission_error",
           "cv-proxy: GLM models go to Z.ai or OpenCode Go, and no usable credential that serves this model is stored for this account; add one in the app",
           []}
      end

    if status == 429, do: Logger.warning("[proxy] GLM request refused: #{message}")
    raw = Jason.encode!(%{type: "error", error: %{type: type, message: message}})
    headers = [{"content-type", "application/json"} | extra]
    finish_observe(observe, %{status: status, headers: headers, chunks: raw, aborted: false})

    conn
    |> merge_resp_headers(extra)
    |> api_error(status, type, message)
    |> halt()
  end

  defp without_ratelimit(nil), do: nil

  defp without_ratelimit(observe) do
    fn status, headers, raw, aborted ->
      observe.(
        status,
        Enum.reject(headers, fn {k, _} -> String.starts_with?(k, "anthropic-ratelimit") end),
        raw,
        aborted
      )
    end
  end

  defp read_full_body(conn, acc) do
    case read_body(conn, length: 8_000_000, read_timeout: 60_000) do
      {:ok, chunk, conn} ->
        body = IO.iodata_to_binary([acc, chunk])
        if byte_size(body) > @max_body, do: {:error, :too_large}, else: {:ok, body, conn}

      {:more, chunk, conn} ->
        if IO.iodata_length([acc, chunk]) > @max_body,
          do: {:error, :too_large},
          else: read_full_body(conn, [acc, chunk])

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A one-dash text block ahead of the system prompt's first block, on the
  # requests that go to Anthropic. The API refuses both an empty block and a
  # whitespace-only one ("400 system: text content blocks must be non-empty",
  # then "...must contain non-whitespace text", both measured live 2026-11-27),
  # so the block carries "-". A string `system` becomes blocks with the dash
  # one first. Anything that is not a POST model call (/v1/messages, or a
  # thread's) with a system passes through byte for byte: count_tokens and the
  # other side calls too (until 2026-12-18 a prefix match padded those); a
  # body that does not decode passes through too, so a broken request still
  # reaches Anthropic to be refused there.
  defp pad_system(%Plug.Conn{method: "POST"}, path, body) when is_binary(path) and is_binary(body) do
    with true <- Request.generation?(Request.endpoint(path)),
         {:ok, json} when is_map(json) <- Jason.decode(body),
         blocks when is_list(blocks) and blocks != [] <- system_blocks(json["system"]),
         false <- already_padded?(blocks) do
      Jason.encode!(Map.put(json, "system", [%{"type" => "text", "text" => "-"} | blocks]))
    else
      _ -> body
    end
  end

  defp pad_system(_conn, _path, body), do: body

  defp system_blocks(blocks) when is_list(blocks), do: blocks
  defp system_blocks(s) when is_binary(s) and s != "", do: [%{"type" => "text", "text" => s}]
  defp system_blocks(_), do: nil

  # The padding is idempotent: the block itself goes through the proxy on a
  # retried request, and the model must never see two.
  defp already_padded?(blocks),
    do: match?(%{"type" => "text", "text" => blank} when blank in ["", " ", "-"], hd(blocks))

  # Returns the response observer for a model request, or nil. Never raises:
  # whatever happens here, the request still goes upstream.
  # Model calls only (Request.generation?/1): a side call (count_tokens,
  # evaluate_safeguards, ...) carries messages that are not a turn, and was
  # read as one until 2026-12-18.
  defp observe_request(conn, user, seat, endpoint, body) do
    sid = Request.header(conn.req_headers, "x-claude-code-session-id")

    if conn.method == "POST" and sid not in [nil, ""] and Request.generation?(endpoint) do
      json = Jason.decode!(body)
      class = Request.classify(conn.req_headers, json)
      agent_id = Request.header(conn.req_headers, "x-claude-code-agent-id")

      Observer.request(sid, user.id, seat, %{
        class: class,
        agent_id: agent_id,
        messages: json["messages"] || [],
        model: json["model"],
        account: Request.account(json),
        provides: provides(conn.req_headers),
        # A thread's continue may carry only the new messages (Observer.new_items/4).
        thread: thread_kind(endpoint)
      })

      fn status, headers, raw, aborted ->
        Observer.response(sid, %{
          class: class,
          agent_id: agent_id,
          status: status,
          headers: headers,
          content_type: Request.header(headers, "content-type"),
          raw: raw,
          aborted: aborted
        })
      end
    end
  rescue
    e ->
      Logger.warning("[proxy] request observation failed: #{Exception.message(e)}")
      nil
  end

  # Relays one exchange. Returns the halted conn, or `{:held, acc}` when a
  # pooled request was answered 401/429 and nothing was sent to the client yet.
  # What a seat that retired patches hands to the proxy (see Proxy.Observer).
  # Unknown names are ignored rather than trusted.
  defp provides(headers) do
    case Request.header(headers, "x-claudiverse-provides") do
      nil ->
        []

      v ->
        v
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)
        |> Enum.filter(&(&1 in @provides))
    end
  end

  # Whose main-loop model call this is, for auto-resume (AutoResume): the seat
  # it is reported for when its stream starts, ends or is refused. Nil for
  # anything else, and when tracking is off.
  defp resume_key(conn, user, seat, endpoint, body) do
    if is_binary(seat) and conn.method == "POST" and Request.generation?(endpoint) and
         Application.get_env(:claudiverse_server, AutoResume, [])[:track] != false and
         Request.main_loop?(conn.req_headers, body) do
      {user.id, seat, Request.header(conn.req_headers, "x-claude-code-session-id")}
    end
  end

  defp forward(conn, path, body, observe, lease, resume) do
    upstream =
      Application.get_env(:claudiverse_server, :proxy_upstream, "https://api.anthropic.com")

    headers = upstream_headers(conn)

    # Any Anthropic-bound request: the version header is stamped when the
    # seat sent none (ensure_version/1). A missing one is a bare upstream 400
    # on every account kind (measured live 2026-11-27, an OAuth lease).
    headers =
      case lease do
        nil ->
          ensure_version(headers)

        %{kind: "api_key", access_token: t} ->
          api_key_headers(headers, t)

        %{access_token: t} ->
          headers
          |> ensure_version()
          |> List.keystore("authorization", 0, {"authorization", "Bearer " <> t})
      end

    # A pooled request's 401/429 is held for the pool to act on; an API key's
    # 400 too, which is how the API says its spend limit or credit is gone.
    relay(
      conn,
      upstream_url(conn, upstream, path),
      headers,
      body,
      observe,
      held_statuses(lease) ++ if(conn.assigns[:keep_online_refused], do: [400], else: []),
      resume,
      anthropic_relay_opts(conn, path, body, lease)
    )
  end

  # Usage statistics for an Anthropic call (UsageStats): the account it went
  # out on (a pool lease's label, else the seat's own login). Model calls, a
  # thread's included, and evaluate_safeguards (auto mode's safety check, a
  # billed call pool pacing must see) when its answer carries a usage: its
  # answer's shape is NOT measured, so one without usage writes no row rather
  # than a zero-token one. The other side calls (count_tokens, ...) are not
  # recorded. A pooled thread's 2xx pins it to the lease's account here,
  # wherever the request was served (a create may have failed over).
  defp anthropic_relay_opts(conn, path, body, lease) do
    endpoint = conn.assigns[:endpoint] || Request.endpoint(path, body)
    safeguards? = Request.safeguards?(path)

    case conn.assigns[:usage_ctx] do
      %{} = ctx when safeguards? ->
        [
          on_done: fn info ->
            if is_map(info[:usage]),
              do: record_anthropic(ctx, info, body, lease)
          end
        ]

      %{} = ctx ->
        if Request.generation?(endpoint) do
          [
            on_done: fn info ->
              record_anthropic(ctx, info, body, lease)
              pin_thread(endpoint, info, lease, ctx.seat)
            end
          ]
        else
          []
        end

      _ ->
        []
    end
  end

  defp pin_thread({:thread, id, kind}, %{kind: k, status: s}, %{auth_id: auth_id, label: label}, seat)
       when k != :held and is_integer(s) and s in 200..299 do
    case Threads.lookup(id) do
      {:ok, %{auth_id: ^auth_id}} ->
        :ok

      _ ->
        Logger.info("[proxy] thread #{id} (#{kind}, via #{seat}) pinned to #{label}")
        Threads.pin(id, auth_id, label)
    end
  end

  defp pin_thread(_endpoint, _info, _lease, _seat), do: :ok

  defp record_anthropic(ctx, info, body, lease) do
    UsageStats.record(%{
      user_id: ctx.user_id,
      seat: ctx.seat,
      provider: "anthropic",
      account: if(lease, do: lease.label, else: "own login"),
      model: info[:model] || request_model(body),
      usage: info[:usage],
      status: info[:status],
      error: info[:error],
      stop_reason: info[:stop_reason]
    })

    if info[:stop_reason] == "refusal",
      do: Logger.warning("[proxy] #{ctx.seat}: #{info[:model] || request_model(body)} REFUSED (stop_reason refusal)")
  end

  # The model a request names, read from its first bytes (Claude Code writes
  # "model" first); for a refused call, whose answer names none.
  defp request_model(body) when is_binary(body) do
    case Regex.run(~r/"model"\s*:\s*"([^"]{1,80})"/, binary_part(body, 0, min(byte_size(body), 400))) do
      [_, m] -> m
      _ -> nil
    end
  end

  defp request_model(_), do: nil

  defp held_statuses(nil), do: []
  defp held_statuses(%{kind: "api_key"}), do: [400, 401, 429]
  defp held_statuses(_lease), do: [401, 429]

  # Every Anthropic request needs anthropic-version; the API answers a bare
  # 400 "header is required" without it. The SDK sends it, but a seat request
  # that does not (measured live 2026-11-27, pooled on a key) must not die
  # for it, so the proxy stamps the current version when the seat sent none.
  defp ensure_version(headers) do
    if List.keyfind(headers, "anthropic-version", 0),
      do: headers,
      else: [{"anthropic-version", "2023-06-01"} | headers]
  end

  # A pay-per-token key authenticates with `x-api-key`. The seat's placeholder
  # bearer goes, and so do the `oauth-*` betas, which the API refuses without
  # an OAuth token. The request is dressed as the pi coding harness would send
  # it (operator 2026-11-27): its user-agent, and the same feature betas —
  # nothing that names Claude Code.
  defp api_key_headers(headers, key) do
    headers
    |> ensure_version()
    |> List.keydelete("authorization", 0)
    |> List.keystore("x-api-key", 0, {"x-api-key", key})
    |> List.keystore("user-agent", 0, {"user-agent", "pi/0.84.0 (darwin; node/v22.19.0; arm64)"})
    |> Enum.flat_map(fn
      {"anthropic-beta", betas} ->
        # The API's Claude-Code filter keys on this too: with an API key, the
        # claude-code-* betas are refused like the empty-balance error
        # ("credit balance is too low", measured 2026-11-27 — a filter, not a
        # balance; plain requests on the same key answered 200). oauth-* is
        # already gone; the rest of the betas stay.
        case betas |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "" or String.starts_with?(&1, ["oauth-", "claude-code-"]))) do
          [] -> []
          kept -> [{"anthropic-beta", Enum.join(kept, ",")}]
        end

      h ->
        [h]
    end)
  end

  defp upstream_url(conn, upstream, path),
    do: upstream <> path <> if(conn.query_string == "", do: "", else: "?" <> conn.query_string)

  defp upstream_headers(conn),
    do:
      for({k, v} <- conn.req_headers, k not in @hop_by_hop, k not in @strip_upstream, do: {k, v})

  # Relays one exchange to `url`. Returns the halted conn, or `{:held, acc}`
  # when the answer's status is in `hold` and nothing was sent to the client
  # yet.
  defp relay(conn, url, headers, body, observe, hold, resume, opts \\ []) do
    req = Finch.build(conn.method, url, headers, body)

    acc = %{
      started: System.monotonic_time(:millisecond),
      ttfb_ms: nil,
      conn: conn,
      status: nil,
      headers: [],
      chunks: [],
      aborted: false,
      hold: hold,
      held: false,
      sse_error: nil,
      resume: resume,
      streaming: false
    }

    result =
      case opts[:first_byte_ms] do
        nil ->
          Finch.stream_while(req, @finch, acc, &on_stream/2,
            # Between chunks, not overall: a long generation streams for minutes.
            receive_timeout: 600_000
          )

        ms ->
          stream_async(req, acc, ms)
      end

    done(opts[:on_done], result)

    # However it ended; `clean` when the whole response reached the seat. A
    # server that stops kills this process before here, or ends the stream
    # unclean, which is how a restart leaves the seat in flight (AutoResume).
    case result do
      {:ok, %{streaming: true, resume: key} = acc} ->
        AutoResume.Server.stream_ended(key, not acc.aborted and acc.sse_error == nil)

      {:error, _, %{streaming: true, resume: key}} ->
        AutoResume.Server.stream_ended(key, false)

      _ ->
        :ok
    end

    case result do
      {:no_first_byte, acc} ->
        {:no_first_byte, acc}

      {:ok, %{held: true} = acc} ->
        {:held, acc}

      {:ok, %{conn: conn} = acc} ->
        log_stream_end(conn, acc, nil)
        finish_observe(observe, acc)
        halt(conn)

      {:error, error, %{conn: conn} = acc} ->
        if acc.status == nil do
          Logger.warning("[proxy] upstream error before response: #{inspect(error)}")

          conn
          |> api_error(502, "api_error", "cv-proxy: upstream unreachable: #{inspect(error)}")
          |> halt()
        else
          log_stream_end(conn, acc, error)
          finish_observe(observe, %{acc | aborted: true})
          halt(conn)
        end
    end
  end

  # How a streamed response ended, when not cleanly: Claude Code says only
  # "Server error mid-response" for all of these, and Phoenix's "Chunked 200"
  # line is written when the headers go out, so nothing else tells them apart.
  # MEASURED 2026-10-07 23:57: lorem-orchestrator's turn died that way and
  # the log could not say whether Anthropic or the proxy ended it.
  defp log_stream_end(conn, acc, upstream_error) do
    cond do
      upstream_error ->
        Logger.warning(
          "[proxy] #{conn.request_path}: upstream stream failed mid-response (#{inspect(upstream_error)}), #{IO.iodata_length(acc.chunks)} bytes relayed"
        )

      acc.aborted ->
        Logger.info("[proxy] #{conn.request_path}: the client hung up mid-stream (an interrupt)")

      acc.sse_error ->
        Logger.warning(
          "[proxy] #{conn.request_path}: upstream sent an error event mid-stream: #{acc.sse_error}"
        )

      true ->
        :ok
    end
  end

  defp on_stream({:status, status}, acc),
    do:
      {:cont,
       %{acc | status: status, held: status in acc.hold, ttfb_ms: System.monotonic_time(:millisecond) - acc.started}}

  defp on_stream({:headers, headers}, %{held: true} = acc), do: {:cont, %{acc | headers: headers}}

  defp on_stream({:headers, headers}, acc) do
    resp_headers = for {k, v} <- headers, k not in @hop_by_hop, do: {k, v}

    conn =
      acc.conn
      |> merge_resp_headers(resp_headers)
      |> no_transform()
      |> send_chunked(acc.status)

    # The model answered: the seat's turn is alive, and a response is in
    # flight to it until this exchange ends.
    streaming = acc.resume != nil and acc.status == 200
    if streaming, do: AutoResume.Server.stream_started(acc.resume)

    {:cont, %{acc | conn: conn, headers: headers, streaming: streaming}}
  end

  defp on_stream({:data, data}, %{held: true} = acc),
    do: {:cont, %{acc | chunks: [acc.chunks, data]}}

  defp on_stream({:data, data}, acc) do
    case chunk(acc.conn, data) do
      {:ok, conn} ->
        {:cont,
         %{
           acc
           | conn: conn,
             chunks: [acc.chunks, data],
             sse_error: acc.sse_error || sse_error(data)
         }}

      {:error, _closed} ->
        # The client hung up mid-stream — an interrupt (Esc). Stop reading a
        # response nobody will see.
        {:halt, %{acc | aborted: true}}
    end
  end

  defp on_stream(_other, acc), do: {:cont, acc}

  # 🔑 THE HANG GUARD (2026-11-29). Finch's receive_timeout is per chunk, so
  # the first byte got the same 600 s as a gap mid-stream, and a provider that
  # never answers held a seat 6-10 minutes per attempt (MEASURED 2026-11-28:
  # OpenCode Go on stadia-flasher-glm's 725k-token prompt, three times). As an
  # async request the first response gets its own deadline, `first_ms`, and
  # the stream after it the usual 600 s between chunks. Same callbacks, same
  # results as stream_while, plus `{:no_first_byte, acc}`.
  defp stream_async(req, acc, first_ms) do
    ref = Finch.async_request(req, @finch, receive_timeout: 600_000)
    async_loop(ref, acc, first_ms)
  end

  defp async_loop(ref, acc, first_ms) do
    wait = if acc.status == nil, do: first_ms, else: 600_000

    receive do
      {^ref, :done} ->
        {:ok, acc}

      {^ref, {:error, e}} ->
        {:error, e, acc}

      {^ref, msg} ->
        case on_stream(msg, acc) do
          {:cont, acc} ->
            async_loop(ref, acc, first_ms)

          {:halt, acc} ->
            Finch.cancel_async_request(ref)
            {:ok, acc}
        end
    after
      wait ->
        Finch.cancel_async_request(ref)
        if acc.status == nil, do: {:no_first_byte, acc}, else: {:error, :timeout, acc}
    end
  end

  # How an exchange ended, for whoever asked to hear (Proxy.GlmRoutes).
  defp done(nil, _result), do: :ok

  defp done(fun, result) do
    info =
      case result do
        {:no_first_byte, acc} ->
          %{kind: :no_first_byte, status: nil, ttfb_ms: nil, waited_ms: System.monotonic_time(:millisecond) - acc.started}

        {:ok, %{held: true} = acc} ->
          %{kind: :held, status: acc.status, ttfb_ms: acc.ttfb_ms, error: error_message(acc)}

        {:ok, acc} ->
          kind = if acc.aborted, do: :aborted, else: if(acc.status == 200 and acc.sse_error == nil, do: :ok, else: :error)
          answer = if kind in [:ok, :aborted], do: answered(acc)

          %{
            kind: kind,
            status: acc.status,
            ttfb_ms: acc.ttfb_ms,
            usage: (answer && answer["usage"]) || json_usage(acc, kind),
            model: answer && answer["model"],
            stop_reason: answer && answer["stop_reason"],
            prompt_tokens: if(kind == :ok, do: prompt_size(answer)),
            error: if(kind == :error, do: acc.sse_error || error_message(acc))
          }

        {:error, e, acc} ->
          %{kind: :error, status: acc.status, ttfb_ms: acc.ttfb_ms, error: inspect(e)}
      end

    fun.(info)
  rescue
    e -> Logger.warning("[proxy] exchange not reported: #{Exception.message(e)}")
  end

  # A top-level `usage` in a JSON answer that is not a message (an
  # evaluate_safeguards answer, if it has one: its shape is not measured).
  defp json_usage(acc, :ok) do
    if String.contains?(Request.header(acc.headers, "content-type") || "", "json") do
      case Jason.decode(IO.iodata_to_binary(acc.chunks)) do
        {:ok, %{"usage" => u}} when is_map(u) -> u
        _ -> nil
      end
    end
  rescue
    _ -> nil
  end

  defp json_usage(_acc, _kind), do: nil

  # The answer as one message (its usage and model), from a stream or a body.
  defp answered(acc) do
    Request.assistant(Request.header(acc.headers, "content-type"), IO.iodata_to_binary(acc.chunks))
  rescue
    _ -> nil
  end

  # The prompt's real size, from the answer's usage: what was sent new, read
  # from cache and written to it.
  defp prompt_size(%{"usage" => u}) when is_map(u),
    do: Enum.sum(for k <- ~w(input_tokens cache_read_input_tokens cache_creation_input_tokens), is_integer(u[k]), do: u[k])

  defp prompt_size(_), do: nil

  # An SSE `error` event (overloaded_error, api_error) inside a 200 stream;
  # a chunk may split it, so only the event's own line is looked for.
  defp sse_error(data) do
    case :binary.match(data, "event: error") do
      :nomatch ->
        nil

      {at, _} ->
        data |> binary_part(at, min(300, byte_size(data) - at)) |> String.replace("\n", " ")
    end
  end

  defp finish_observe(nil, _acc), do: :ok

  defp finish_observe(observe, acc) do
    observe.(acc.status || 499, acc.headers, IO.iodata_to_binary(acc.chunks), acc.aborted)
  rescue
    e -> Logger.warning("[proxy] response observation failed: #{Exception.message(e)}")
  end

  # An error in the API's own shape, so Claude Code reports and retries it as
  # it would an upstream one.
  defp api_error(conn, status, type, message) do
    conn
    |> put_resp_content_type("application/json")
    |> no_transform()
    |> send_resp(status, Jason.encode!(%{type: "error", error: %{type: type, message: message}}))
  end

  # Claude Code sends `accept-encoding: gzip`, and Bandit would otherwise
  # compress what we relay — the SSE stream included, re-encoding the API's
  # bytes on their way through. `no-transform` is the standard way to say a
  # response must pass unaltered, and Bandit honours it.
  defp no_transform(conn) do
    case get_resp_header(conn, "cache-control") do
      [] ->
        put_resp_header(conn, "cache-control", "no-transform")

      [cc | _] ->
        if cc =~ "no-transform",
          do: conn,
          else: put_resp_header(conn, "cache-control", cc <> ", no-transform")
    end
  end
end
