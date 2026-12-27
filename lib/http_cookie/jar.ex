defmodule HttpCookie.Jar do
  @moduledoc """
  HTTP Cookie Jar

  Handles storing cookies from response headers, preparing cookie headers for requests, etc.

  Implemented according to [RFC6265](https://datatracker.ietf.org/doc/html/rfc6265)
  """

  import HttpCookie.Util, only: [pretty_module: 1]

  alias HttpCookie
  alias HttpCookie.URL

  defstruct [:cookies, :opts]

  @type t :: %__MODULE__{
          cookies: map(),
          opts: keyword()
        }

  defmodule DomainCookies do
    @moduledoc false

    @type t :: %__MODULE__{
            count: integer(),
            cookies: map()
          }

    defstruct count: 0,
              cookies: %{}
  end

  @doc """
  Creates a new empty cookie jar.

  ## Options

  - `:max_cookies` - maximum number of cookies stored, positive integer or :infinity, default: 5_000
  - `:max_cookies_per_domain` - maximum number of cookies stored per domain, positive integer or :infinity, default: 100
  - `:cookie_opts` - options passed to HttpCookie.from_cookie_string/3
  """
  @spec new() :: %__MODULE__{}
  @spec new(opts :: keyword()) :: %__MODULE__{}
  def new(opts \\ []) do
    validate_opts!(opts)

    %__MODULE__{
      cookies: %{},
      opts: opts
    }
  end

  @doc """
  Processes the response header list for the given request URL.
  Parses set-cookie headers and stores valid cookies.

  Header names and values must be strings. For a `Req.Response`, get them with
  `Req.get_headers_list/1`.

  If the request URL isn't secure (https), cookies that would overwrite an existing
  `Secure` cookie with the same name and a matching domain and path are ignored.
  """
  @spec put_cookies_from_headers(jar :: t(), request_url :: URI.t(), headers :: [{String.t(), String.t()}]) :: t()
  def put_cookies_from_headers(jar, request_url, headers) do
    cookie_opts = Keyword.get(jar.opts, :cookie_opts, [])

    # All cookies of a response have the same request host and default path, so both are only
    # computed once. The default path of "/a/b/" is "/a/b", so adding a "/" doesn't change it.
    request_url = %{
      request_url
      | host: URL.canonicalize_domain(request_url.host),
        path: URL.default_path(request_url) <> "/"
    }

    cookies =
      headers
      |> Enum.filter(fn {k, _} -> k =~ ~r/^set-cookie$/i end)
      |> Enum.flat_map(fn {_, header} ->
        case HttpCookie.from_cookie_string(header, request_url, cookie_opts) do
          {:ok, cookie} -> [cookie]
          _ -> []
        end
      end)
      |> reject_secure_overlays(jar, request_url)

    put_cookies(jar, cookies)
  end

  @doc """
  Stores the provided cookies in the jar.

  Unlike `put_cookies_from_headers/3`, this doesn't know which URL the cookies came
  from, so it can't prevent cookies received over an insecure connection from
  overwriting existing `Secure` cookies. Prefer `put_cookies_from_headers/3` for
  cookies received in responses.
  """
  @spec put_cookies(jar :: %__MODULE__{}, cookies :: list(HttpCookie.t())) :: %__MODULE__{}
  def put_cookies(jar, cookies) do
    Enum.reduce(cookies, jar, fn cookie, jar ->
      put_cookie(jar, cookie, clear_expired: false, apply_limits: false)
    end)
    |> clear_expired_cookies()
    |> apply_limits()
  end

  @doc """
  Stores the provided cookie in the jar.

  Every call goes through the whole jar to remove expired and excess cookies, so use
  `put_cookies/2` to store many cookies. See its docs for a caveat about `Secure` cookies.
  """
  @spec put_cookie(jar :: %__MODULE__{}, cookie :: HttpCookie.t()) :: %__MODULE__{}
  @spec put_cookie(jar :: %__MODULE__{}, cookie :: HttpCookie.t(), opts :: list()) ::
          %__MODULE__{}
  def put_cookie(jar, cookie, opts \\ []) do
    clear_expired? = Keyword.get(opts, :clear_expired, true)
    apply_limits? = Keyword.get(opts, :apply_limits, true)

    jar =
      Map.update!(jar, :cookies, fn cookies ->
        Map.put_new(cookies, cookie.domain, %DomainCookies{})
      end)

    jar
    |> put_or_update_cookie(cookie)
    |> then(fn jar ->
      if clear_expired? do
        clear_expired_cookies(jar)
      else
        jar
      end
    end)
    |> then(fn jar ->
      if apply_limits? do
        apply_limits(jar)
      else
        jar
      end
    end)
  end

  @doc """
  Formats the cookie for sending in a request header for the provided URL.
  """
  @spec get_cookie_header_value(jar :: %__MODULE__{}, request_url :: URI.t()) ::
          {:ok, String.t(), %__MODULE__{}} | {:error, :no_matching_cookies}
  def get_cookie_header_value(jar, request_url) do
    {cookies, updated_jar} = get_matching_cookies(jar, request_url)

    if Enum.empty?(cookies) do
      {:error, :no_matching_cookies}
    else
      header_value =
        cookies
        |> Enum.map_join("; ", &HttpCookie.to_header_value/1)

      {:ok, header_value, updated_jar}
    end
  end

  @doc """
  Gets all the cookies in the store which match the given request URL.
  """
  @spec get_matching_cookies(jar :: %__MODULE__{}, request_url :: URI.t()) ::
          {list(HttpCookie.t()), %__MODULE__{}}
  # Skip canonicalizing the request URL when there's nothing to match it against
  def get_matching_cookies(%{cookies: cookies} = jar, _request_url) when map_size(cookies) == 0, do: {[], jar}

  def get_matching_cookies(jar, request_url) do
    now = DateTime.utc_now()

    matching_cookies =
      case HttpCookie.request_matcher(request_url) do
        nil ->
          []

        matcher ->
          jar
          |> all_cookies()
          |> Enum.filter(fn cookie ->
            !HttpCookie.expired?(cookie, now) and HttpCookie.matches_request?(cookie, matcher)
          end)
          |> sort_cookies()
      end

    now = DateTime.utc_now()

    updated_jar =
      Enum.reduce(matching_cookies, jar, fn cookie, updated_jar ->
        update_in(
          updated_jar,
          cookie_access_path(cookie),
          &HttpCookie.update_last_access_time(&1, now)
        )
      end)

    {matching_cookies, updated_jar}
  end

  @doc """
  Removes cookies which expired before the provided time from the jar.

  Uses the current time if no time is provided.
  """
  @spec clear_expired_cookies(jar :: %__MODULE__{}) :: %__MODULE__{}
  @spec clear_expired_cookies(jar :: %__MODULE__{}, now :: DateTime.t()) :: %__MODULE__{}
  def clear_expired_cookies(jar, now \\ DateTime.utc_now()) do
    keep_cookies(jar, &(!HttpCookie.expired?(&1, now)))
  end

  @doc """
  Removes session cookies from the jar.

  Cookies which don't have an explicit expiry time set are considered session cookies and they expire when a user session ends.
  """
  @spec clear_session_cookies(jar :: %__MODULE__{}) :: %__MODULE__{}
  def clear_session_cookies(jar) do
    keep_cookies(jar, & &1.persistent?)
  end

  # Keeps the cookies for which keep? returns true and drops domains left without cookies.
  defp keep_cookies(jar, keep?) do
    updated_cookies =
      jar.cookies
      |> Map.new(fn {domain, %{cookies: domain_cookies}} ->
        %{
          result: result,
          kept: kept
        } = filter_with_count(domain_cookies, fn {_k, c} -> keep?.(c) end)

        {domain, %{count: kept, cookies: Map.new(result)}}
      end)
      |> Map.reject(fn {_domain, %{count: count}} -> count == 0 end)

    %{jar | cookies: updated_cookies}
  end

  defp put_or_update_cookie(jar, cookie) do
    cookie_access_path = cookie_access_path(cookie)

    case get_in(jar, cookie_access_path) do
      nil ->
        count_access_path = count_access_path(cookie)
        domain_cookie_count = get_in(jar, count_access_path)

        jar
        |> put_in(cookie_access_path, cookie)
        |> put_in(count_access_path, domain_cookie_count + 1)

      old_cookie ->
        # RFC6265bis: if the cookie store contains a cookie with the same name,
        # domain, host-only-flag, and path as the newly-created cookie, the
        # existing cookie is evicted and replaced with the new cookie. A
        # host-only cookie and a domain cookie with the same name and path are
        # stored side by side, and both are sent.
        #
        # Expired cookies count as already evicted, so their creation time isn't kept.
        creation_time =
          if HttpCookie.expired?(old_cookie), do: cookie.creation_time, else: old_cookie.creation_time

        put_in(jar, cookie_access_path, %{cookie | creation_time: creation_time})
    end
  end

  # 2.  The user agent SHOULD sort the cookie-list in the following
  #     order:
  #
  #     *  Cookies with longer paths are listed before cookies with
  #        shorter paths.
  #
  #     *  Among cookies that have equal-length path fields, cookies with
  #        earlier creation-times are listed before cookies with later
  #        creation-times.
  defp sort_cookies(cookies) do
    Enum.sort(cookies, fn lhs_cookie, rhs_cookie ->
      lhs_path_size = byte_size(lhs_cookie.path)
      rhs_path_size = byte_size(rhs_cookie.path)

      if lhs_path_size == rhs_path_size do
        DateTime.before?(lhs_cookie.creation_time, rhs_cookie.creation_time)
      else
        lhs_path_size > rhs_path_size
      end
    end)
  end

  # At any time, the user agent MAY "remove excess cookies" from the
  # cookie store if the number of cookies sharing a domain field exceeds
  # some implementation-defined upper bound (such as 50 cookies).
  #
  # At any time, the user agent MAY "remove excess cookies" from the
  # cookie store if the cookie store exceeds some predetermined upper
  # bound (such as 3000 cookies).
  #
  # When the user agent removes excess cookies from the cookie store, the
  # user agent MUST evict cookies in the following priority order:
  #
  # 1.  Expired cookies.
  #
  # 2.  RFC6265bis: Cookies whose secure-only-flag is false, and which share
  #     a domain field with more than a predetermined number of other cookies.
  #
  # 3.  Cookies that share a domain field with more than a predetermined
  #     number of other cookies.
  #
  # 4.  All cookies.
  #
  # If two cookies have the same removal priority, the user agent MUST
  # evict the cookie with the earliest last-access date first.
  defp apply_limits(%{opts: opts} = jar) do
    max_cookies_per_domain = Keyword.get(opts, :max_cookies_per_domain, 100)
    max_cookies = Keyword.get(opts, :max_cookies, 5_000)

    jar
    |> apply_per_domain_limit(max_cookies_per_domain)
    |> apply_limit(max_cookies)
  end

  defp apply_per_domain_limit(jar, :infinity), do: jar

  defp apply_per_domain_limit(jar, limit) do
    Map.update!(jar, :cookies, fn cookies ->
      Map.new(cookies, fn {domain, %{count: count, cookies: domain_cookies}} ->
        if count > limit do
          updated =
            domain_cookies
            |> Enum.sort_by(fn {_k, c} -> c.last_access_time end, {:desc, DateTime})
            # sorting is stable, so this only moves Secure cookies to the front
            |> Enum.sort_by(fn {_k, c} -> !c.secure_only? end)
            |> Enum.take(limit)

          {domain, %{count: limit, cookies: Map.new(updated)}}
        else
          {domain, %{count: count, cookies: domain_cookies}}
        end
      end)
    end)
  end

  defp apply_limit(jar, :infinity), do: jar

  defp apply_limit(jar, limit) do
    Map.update!(jar, :cookies, fn cookies ->
      total_count =
        cookies
        |> Enum.map(fn {_d, %{count: c}} -> c end)
        |> Enum.sum()

      if total_count > limit do
        updated_cookies =
          jar.cookies
          |> Map.values()
          |> Enum.flat_map(&Map.to_list(&1.cookies))
          |> Enum.sort_by(fn {_k, c} -> c.last_access_time end, {:desc, DateTime})
          |> Enum.take(limit)
          |> Enum.group_by(fn {_k, c} -> c.domain end)
          |> Map.new(fn {domain, cookie_list} ->
            {
              domain,
              %{
                count: length(cookie_list),
                cookies: Map.new(cookie_list)
              }
            }
          end)

        updated_cookies
      else
        cookies
      end
    end)
  end

  # RFC6265bis: a non-secure origin can't set a cookie that would overlay
  # an existing Secure cookie with the same name and a matching domain/path.
  defp reject_secure_overlays([], _jar, _request_url), do: []

  defp reject_secure_overlays(cookies, jar, request_url) do
    if URL.secure?(request_url) do
      cookies
    else
      # expired cookies are only cleared after a put, so some may still be in the jar
      now = DateTime.utc_now()

      secure_cookies =
        jar
        |> all_cookies()
        |> Enum.filter(&(&1.secure_only? and not HttpCookie.expired?(&1, now)))
        |> Enum.group_by(& &1.name)

      domains = cookies |> Enum.map(& &1.domain) |> Enum.uniq() |> Enum.sort_by(&byte_size/1, :desc)

      # There can be thousands of new and thousands of Secure cookies. Comparing all of them
      # with each other takes too long, so the paths are looked up instead.
      protected_paths =
        cookies
        |> Enum.map(& &1.name)
        |> Enum.uniq()
        |> Map.new(&{&1, protected_paths(Map.get(secure_cookies, &1, []), domains)})

      # New cookies without a Path all have the same one, so each combination is checked once
      overlaying =
        cookies
        |> Enum.uniq_by(&{&1.name, &1.domain, &1.path})
        |> Enum.filter(&overlays?(&1, protected_paths[&1.name]))
        |> MapSet.new(&{&1.name, &1.domain, &1.path})

      Enum.reject(cookies, &({&1.name, &1.domain, &1.path} in overlaying))
    end
  end

  # Returns the paths of the Secure cookies, each with the size of the longest domain it's
  # protected on, and the sizes of those paths.
  defp protected_paths(secure_cookies, domains) do
    paths =
      secure_cookies
      |> Enum.group_by(& &1.path, &longest_overlap(&1.domain, domains))
      |> Map.new(fn {path, domain_sizes} -> {path, Enum.max(domain_sizes)} end)

    {paths, paths |> Map.keys() |> Enum.map(&byte_size/1) |> Enum.uniq() |> Enum.sort()}
  end

  # The domains of new cookies are the request host and its parent domains. A domain that
  # overlaps with one of them also overlaps with the shorter ones, so the longest is enough.
  defp longest_overlap(secure_domain, domains) do
    Enum.find_value(domains, 0, fn domain ->
      if URL.domain_match?(secure_domain, domain) or URL.domain_match?(domain, secure_domain), do: byte_size(domain)
    end)
  end

  # The new cookie's path has to path-match a protected path, so it's either the same or
  # starts with it. Only its beginnings with the size of a protected path are looked up.
  defp overlays?(%{path: path, domain: domain}, {protected_paths, sizes}) do
    sizes
    |> Enum.take_while(&(&1 <= byte_size(path)))
    |> Enum.any?(
      &(path_boundary?(path, &1) and byte_size(domain) <= Map.get(protected_paths, binary_part(path, 0, &1), 0))
    )
  end

  # Same rules as in URL.path_match?/2
  defp path_boundary?(path, size) do
    size == byte_size(path) or :binary.at(path, size) == ?/ or :binary.at(path, size - 1) == ?/
  end

  defp all_cookies(jar) do
    jar.cookies
    |> Map.values()
    |> Enum.flat_map(&Map.values(&1.cookies))
  end

  defp count_access_path(cookie) do
    [Access.key(:cookies), cookie.domain, Access.key(:count)]
  end

  defp cookie_access_path(cookie) do
    [Access.key(:cookies), cookie.domain, Access.key(:cookies), {cookie.name, cookie.path, cookie.host_only?}]
  end

  defp filter_with_count(list, fun) do
    list
    |> Enum.reverse()
    |> Enum.reduce(%{result: [], kept: 0, discarded: 0}, fn item, acc ->
      if fun.(item) do
        %{acc | result: [item | acc.result], kept: acc.kept + 1}
      else
        %{acc | discarded: acc.discarded + 1}
      end
    end)
  end

  defp validate_opts!(opts) when is_list(opts) do
    {cookie_opts, opts} = Keyword.pop(opts, :cookie_opts, [])
    Enum.each(opts, fn {k, v} -> validate_opt!(k, v) end)
    HttpCookie.validate_opts!(cookie_opts)
  end

  @max_cookie_opt_keys [:max_cookies, :max_cookies_per_domain]

  defp validate_opt!(k, :infinity) when k in @max_cookie_opt_keys do
    :ok
  end

  defp validate_opt!(k, cnt) when k in @max_cookie_opt_keys and is_integer(cnt) and cnt > 0 do
    :ok
  end

  defp validate_opt!(k, val) when k in @max_cookie_opt_keys do
    raise ArgumentError,
          "[#{pretty_module(__MODULE__)}] invalid value for :#{k} option: #{inspect(val)}\n\n expected :infinity or an integer > 0"
  end

  defp validate_opt!(k, _) do
    raise ArgumentError, "[#{pretty_module(__MODULE__)}] invalid option #{inspect(k)}"
  end
end
