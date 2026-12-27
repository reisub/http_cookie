defmodule HttpCookie.ReqTest do
  use ExUnit.Case, async: true

  alias HttpCookie.ReqPlugin

  test "end-to-end" do
    plug =
      fn
        %{request_path: "/one"} = conn ->
          conn
          |> Plug.Conn.put_resp_header("set-cookie", "foo=bar")
          |> Plug.Conn.resp(200, "Have a cookie")

        %{request_path: "/two"} = conn ->
          conn = Plug.Conn.fetch_cookies(conn)
          assert conn.req_cookies == %{"foo" => "bar"}

          conn
          |> Plug.Conn.prepend_resp_headers([
            {"set-cookie", "foo2=bar2"},
            {"set-cookie", "foo3=bar3"}
          ])
          |> Plug.Conn.resp(200, "Have some more")

        %{request_path: "/three"} = conn ->
          conn = Plug.Conn.fetch_cookies(conn)
          assert conn.req_cookies == %{"foo" => "bar", "foo2" => "bar2", "foo3" => "bar3"}

          conn
          |> Plug.Conn.resp(200, "No more cookies for you, come back one year")
      end

    empty_jar = HttpCookie.Jar.new()

    req =
      Req.new(base_url: "https://example.com", plug: plug)
      |> ReqPlugin.attach(cookie_jar: empty_jar)

    assert %{private: %{cookie_jar: updated_jar}} = Req.get!(req, url: "/one")

    original_access_time =
      updated_jar.cookies
      |> Map.fetch!("example.com")
      |> Map.fetch!(:cookies)
      |> Map.fetch!({"foo", "/", true})
      |> Map.fetch!(:last_access_time)

    assert %{private: %{cookie_jar: updated_jar}} =
             Req.get!(req, url: "/two", cookie_jar: updated_jar)

    assert %{private: %{cookie_jar: updated_jar}} =
             Req.get!(req, url: "/three", cookie_jar: updated_jar)

    updated_access_time =
      updated_jar.cookies
      |> Map.fetch!("example.com")
      |> Map.fetch!(:cookies)
      |> Map.fetch!({"foo", "/", true})
      |> Map.fetch!(:last_access_time)

    assert DateTime.after?(updated_access_time, original_access_time)
  end

  test "picks up cookies from redirect response" do
    plug =
      fn
        %{request_path: "/redirect-me"} = conn ->
          conn
          |> Plug.Conn.put_resp_header("set-cookie", "redirected=yes")
          |> Plug.Conn.put_resp_header("location", "/first-stop")
          |> Plug.Conn.resp(302, "Go away")

        %{request_path: "/first-stop"} = conn ->
          conn = Plug.Conn.fetch_cookies(conn)
          assert conn.req_cookies == %{"redirected" => "yes"}

          conn
          |> Plug.Conn.put_resp_header("set-cookie", "stopped=yeah")
          |> Plug.Conn.put_resp_header("location", "/final-destination")
          |> Plug.Conn.resp(302, "Almost there")

        %{request_path: "/final-destination"} = conn ->
          conn = Plug.Conn.fetch_cookies(conn)
          assert conn.req_cookies == %{"redirected" => "yes", "stopped" => "yeah"}

          Plug.Conn.resp(conn, 200, "You made it!")
      end

    empty_jar = HttpCookie.Jar.new()

    req =
      Req.new(base_url: "https://example.com", plug: plug, redirect_log_level: false)
      |> ReqPlugin.attach(cookie_jar: empty_jar)

    assert %{private: %{cookie_jar: _updated_jar}} = Req.get!(req, url: "/redirect-me")
  end

  test "doesn't leak jar cookies to a redirect target they don't match" do
    plug =
      fn
        %{host: "example.com", request_path: "/redirect-me"} = conn ->
          location = Plug.Conn.fetch_query_params(conn).query_params["to"]

          conn
          |> Plug.Conn.put_resp_header("location", location)
          |> Plug.Conn.resp(302, "Go away")

        conn ->
          assert Plug.Conn.get_req_header(conn, "cookie") == []
          Plug.Conn.resp(conn, 200, "No cookies here")
      end

    jar =
      HttpCookie.Jar.new()
      |> HttpCookie.Jar.put_cookies_from_headers(
        URI.parse("https://example.com/"),
        [{"set-cookie", "session=secret; Secure"}]
      )

    req =
      Req.new(base_url: "https://example.com", plug: plug, redirect_log_level: false)
      |> ReqPlugin.attach(cookie_jar: jar)

    for to <- ["https://other.example/", "http://example.com/plain"] do
      assert %{status: 200} = Req.get!(req, url: "/redirect-me", params: [to: to])
    end
  end

  test "re-applies cookies from the jar on retry" do
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    plug = fn %{request_path: "/retry"} = conn ->
      attempt = Agent.get_and_update(counter, fn n -> {n, n + 1} end)
      conn = Plug.Conn.fetch_cookies(conn)

      case attempt do
        0 ->
          conn
          |> Plug.Conn.put_resp_header("set-cookie", "gained=two")
          |> Plug.Conn.resp(500, "try again")

        _ ->
          assert conn.req_cookies == %{"existing" => "one", "gained" => "two"}
          Plug.Conn.resp(conn, 200, "you made it")
      end
    end

    jar =
      HttpCookie.Jar.new()
      |> HttpCookie.Jar.put_cookies_from_headers(
        URI.parse("https://example.com/"),
        [{"set-cookie", "existing=one"}]
      )

    req =
      Req.new(
        base_url: "https://example.com",
        plug: plug,
        retry_delay: 1,
        retry_log_level: false
      )
      |> ReqPlugin.attach(cookie_jar: jar)

    assert %{status: 200} = Req.get!(req, url: "/retry")
  end

  # Mint, which Req uses by default, refuses to send them over HTTP/1
  test "doesn't send cookies with non-ASCII characters" do
    plug = fn conn ->
      send(self(), {:cookie_header, Plug.Conn.get_req_header(conn, "cookie")})
      Plug.Conn.resp(conn, 200, "")
    end

    url = URI.parse("https://example.com/")

    for {set_cookies, expected} <- [
          {["user=José", "sid=1", "tab=a\tb", "ñ=1", "latin1=\xE9"], ["sid=1; tab=a\tb"]},
          {["user=José"], []}
        ] do
      jar =
        HttpCookie.Jar.put_cookies_from_headers(HttpCookie.Jar.new(), url, Enum.map(set_cookies, &{"set-cookie", &1}))

      req = Req.new(url: url, plug: plug) |> ReqPlugin.attach(cookie_jar: jar)
      assert %{status: 200, private: %{cookie_jar: updated_jar}} = Req.get!(req)
      assert_received {:cookie_header, ^expected}

      # they stay in the jar
      {cookies, _jar} = HttpCookie.Jar.get_matching_cookies(updated_jar, url)
      assert length(cookies) == length(set_cookies)
    end
  end

  test "doesn't override existing cookie header" do
    plug =
      fn
        %{request_path: "/redirect-me"} = conn ->
          conn
          |> Plug.Conn.put_resp_header("set-cookie", "redirected=yes")
          |> Plug.Conn.put_resp_header("location", "/first-stop")
          |> Plug.Conn.resp(302, "Go away")

        %{request_path: "/first-stop"} = conn ->
          conn = Plug.Conn.fetch_cookies(conn)
          assert conn.req_cookies == %{"there-can-only-be" => "one"}

          conn
          |> Plug.Conn.put_resp_header("set-cookie", "stopped=yeah")
          |> Plug.Conn.put_resp_header("location", "/final-destination")
          |> Plug.Conn.resp(302, "Almost there")

        %{request_path: "/final-destination"} = conn ->
          conn = Plug.Conn.fetch_cookies(conn)
          assert conn.req_cookies == %{"there-can-only-be" => "one"}

          Plug.Conn.resp(conn, 200, "You made it!")
      end

    empty_jar = HttpCookie.Jar.new()

    req =
      Req.new(base_url: "https://example.com", plug: plug, redirect_log_level: false)
      |> ReqPlugin.attach(cookie_jar: empty_jar)

    assert %{private: %{cookie_jar: _updated_jar}} =
             Req.get!(req, url: "/redirect-me", headers: [cookie: "there-can-only-be=one"])
  end
end
