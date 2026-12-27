if Code.ensure_loaded?(Req) do
  defmodule HttpCookie.ReqPlugin do
    @moduledoc """
    Automatically manages cookies using http_cookie.

    Cookies which contain anything but printable ASCII characters and tabs are stored in the
    jar, but not sent. Req's default HTTP client would fail every HTTP/1 request with such a
    cookie.

    Req's deprecated `:cache` option isn't supported. When a server answers that the cached
    response is still valid, the cookies of the cached response are stored again and replace
    newer ones.
    """

    @doc """
    Attaches the plugin to the request pipeline.

    ## Request Options

      * `:cookie_jar` - HttpCookie.Jar struct to use, defaults to `nil`
    """
    @spec attach(Req.Request.t(), opts :: keyword()) :: Req.Request.t()
    def attach(%Req.Request{} = request, options \\ []) do
      request
      |> Req.Request.register_options([:cookie_jar])
      |> Req.Request.merge_options(options)
      |> Req.Request.append_request_steps(add_cookies: &add_cookies/1)
      |> Req.Request.prepend_response_steps(update_cookies: &update_cookies/1)
    end

    defp add_cookies(%{options: %{cookie_jar: cookie_jar}} = request) when cookie_jar != nil do
      {request, original_cookie_header} = original_cookie_header(request)
      {cookies, updated_jar} = HttpCookie.Jar.get_matching_cookies(cookie_jar, request.url)
      request = Req.Request.merge_options(request, cookie_jar: updated_jar)

      value =
        cookies
        |> Enum.map(&HttpCookie.to_header_value/1)
        |> Enum.reject(&(&1 =~ ~r/[^\t\x20-\x7E]/))
        |> Enum.join("; ")

      cond do
        # only set the cookie header if the user didn't originally set it
        original_cookie_header -> request
        # drop a header we set on a previous hop (e.g. before a cross-origin redirect)
        value == "" -> Req.Request.delete_header(request, "cookie")
        true -> Req.Request.put_header(request, "cookie", value)
      end
    end

    defp add_cookies(request), do: request

    # Capture the user's original "cookie" header exactly once, on the first run of this
    # step. Req re-runs request steps on every redirect hop and retry attempt, so we stash
    # the original value in the request's private store and reuse it on later runs. This
    # ensures we only avoid overriding a header the *user* set, not one we set ourselves.
    defp original_cookie_header(request) do
      case Req.Request.get_private(request, :http_cookie_orig_cookie_header, :unset) do
        :unset ->
          original_header =
            request
            |> Req.Request.get_header("cookie")
            |> List.first()

          request =
            Req.Request.put_private(request, :http_cookie_orig_cookie_header, original_header)

          {request, original_header}

        original_header ->
          {request, original_header}
      end
    end

    defp update_cookies({%{options: %{cookie_jar: cookie_jar}} = request, response}) when cookie_jar != nil do
      headers = Req.get_headers_list(response)

      updated_jar =
        (response.private[:cookie_jar] || cookie_jar)
        |> HttpCookie.Jar.put_cookies_from_headers(request.url, headers)

      request = Req.Request.merge_options(request, cookie_jar: updated_jar)
      response = Req.Response.put_private(response, :cookie_jar, updated_jar)

      {request, response}
    end

    defp update_cookies({request, response}), do: {request, response}
  end
end
