defmodule HttpCookie.Parser do
  @moduledoc false

  alias HttpCookie.DateParser

  @spec earliest_expiry_time() :: DateTime.t()
  def earliest_expiry_time, do: ~U[1601-01-01 00:00:00Z]

  @spec latest_expiry_time() :: DateTime.t()
  def latest_expiry_time, do: ~U[9999-12-31T23:59:59Z]

  # 5.5.  Cookie Lifetime Limits

  #  	   When processing cookies with a specified lifetime, either with the
  #  	   Expires or with the Max-Age attribute, the user agent MUST limit the
  #  	   maximum age of the cookie.  The limit SHOULD NOT be greater than 400
  #  	   days (34560000 seconds) in the future.  The RECOMMENDED limit is 400
  #  	   days in the future, but the user agent MAY adjust the limit (see
  #  	   Section 7.2).  Expires or Max-Age attributes that specify a lifetime
  #  	   longer than the limit MUST be reduced to the limit.

  @spec max_cookie_lifetime(opts :: keyword()) :: DateTime.t()
  def max_cookie_lifetime(_opts) do
    DateTime.utc_now()
    |> DateTime.add(34_560_000, :second)
  end

  # 5.2.  The Set-Cookie Header
  # [...]
  # A user agent MUST use an algorithm equivalent to the following
  # algorithm to parse a "set-cookie-string":
  #
  # 1.  If the set-cookie-string contains a %x3B (";") character:
  #
  #        The name-value-pair string consists of the characters up to,
  #        but not including, the first %x3B (";"), and the unparsed-
  #        attributes consist of the remainder of the set-cookie-string
  #        (including the %x3B (";") in question).
  #
  #     Otherwise:
  #
  #        The name-value-pair string consists of all the characters
  #        contained in the set-cookie-string, and the unparsed-
  #        attributes is the empty string.
  #
  # 2.  RFC6265bis: If the name-value-pair string lacks a %x3D ("=")
  #     character, then the name string is empty, and the value string is
  #     the value of name-value-pair.
  #
  #     Otherwise, the (possibly empty) name string consists of the
  #     characters up to, but not including, the first %x3D ("=")
  #     character, and the (possibly empty) value string consists of the
  #     characters after the first %x3D ("=") character.
  #
  # 3.  Remove any leading or trailing WSP characters from the name
  #     string and the value string.
  #
  # 4.  The cookie-name is the name string, and the cookie-value is the
  #     value string.
  def parse_cookie_string(str, request_url, opts) do
    case String.split(str, ";", parts: 2) do
      [name_value_pair] ->
        {name, value} = parse_name_value_pair(name_value_pair)
        {name, value, []}

      [name_value_pair, unparsed_attributes] ->
        {name, value} = parse_name_value_pair(name_value_pair)
        attributes = parse_attributes(unparsed_attributes, request_url, opts)
        {name, value, attributes}
    end
  end

  defp parse_name_value_pair(str) do
    case split_pair(str) do
      [value] -> {"", value}
      [name, value] -> {name, value}
    end
  end

  defp split_pair(str), do: str |> String.split("=", parts: 2) |> Enum.map(&trim_wsp/1)

  # 1.  If the unparsed-attributes string is empty, skip the rest of
  #     these steps.
  #
  # 2.  Discard the first character of the unparsed-attributes (which
  #     will be a %x3B (";") character).
  #
  # 3.  If the remaining unparsed-attributes contains a %x3B (";")
  #     character:
  #
  #        Consume the characters of the unparsed-attributes up to, but
  #        not including, the first %x3B (";") character.
  #
  #     Otherwise:
  #
  #        Consume the remainder of the unparsed-attributes.
  #
  #     Let the cookie-av string be the characters consumed in this step.
  #
  # 4.  If the cookie-av string contains a %x3D ("=") character:
  #
  #        The (possibly empty) attribute-name string consists of the
  #        characters up to, but not including, the first %x3D ("=")
  #        character, and the (possibly empty) attribute-value string
  #        consists of the characters after the first %x3D ("=")
  #        character.
  #
  #     Otherwise:
  #
  #        The attribute-name string consists of the entire cookie-av
  #        string, and the attribute-value string is empty.
  #
  # 5.  Remove any leading or trailing WSP characters from the attribute-
  #     name string and the attribute-value string.
  #
  # 6.  Process the attribute-name and attribute-value according to the
  #     requirements in the following subsections.  (Notice that
  #     attributes with unrecognized attribute-names are ignored.)
  #
  # 7.  Return to Step 1 of this algorithm.
  defp parse_attributes(unparsed_attributes, request_url, opts) do
    unparsed_attributes
    |> String.split(";")
    |> Enum.map(fn cookie_av ->
      case split_pair(cookie_av) do
        [name] -> {String.downcase(name), ""}
        [name, val] -> {String.downcase(name), val}
      end
    end)
    # RFC6265bis: if the attribute-value is longer than 1024 octets, ignore the
    # cookie-av string.
    |> Enum.reject(fn {_name, val} -> byte_size(val) > 1024 end)
    |> Enum.map(&parse_attribute(&1, request_url, opts))
    |> Enum.reject(&is_nil/1)
  end

  # 5.2.1.  The Expires Attribute
  #
  #    If the attribute-name case-insensitively matches the string
  #    "Expires", the user agent MUST process the cookie-av as follows.
  #
  #    Let the expiry-time be the result of parsing the attribute-value as
  #    cookie-date (see Section 5.1.1).
  #
  #    If the attribute-value failed to parse as a cookie date, ignore the
  #    cookie-av.
  #
  #    If the expiry-time is later than the last date the user agent can
  #    represent, the user agent MAY replace the expiry-time with the last
  #    representable date.
  #
  #    If the expiry-time is earlier than the earliest date the user agent
  #    can represent, the user agent MAY replace the expiry-time with the
  #    earliest representable date.
  #
  #    Append an attribute to the cookie-attribute-list with an attribute-
  #    name of Expires and an attribute-value of expiry-time.
  defp parse_attribute({"expires", val}, _request_url, opts) do
    case DateParser.parse(val) do
      {:ok, dt} ->
        max_cookie_lifetime = max_cookie_lifetime(opts)

        cond do
          DateTime.after?(dt, max_cookie_lifetime) ->
            {"Expires", max_cookie_lifetime}

          DateTime.before?(dt, earliest_expiry_time()) ->
            {"Expires", earliest_expiry_time()}

          true ->
            {"Expires", dt}
        end

      {:error, _} ->
        nil
    end
  end

  # 5.2.2.  The Max-Age Attribute
  #
  #    If the attribute-name case-insensitively matches the string "Max-
  #    Age", the user agent MUST process the cookie-av as follows.
  #
  #    If the first character of the attribute-value is not a DIGIT or a "-"
  #    character, ignore the cookie-av.
  #
  #    If the remainder of attribute-value contains a non-DIGIT character,
  #    ignore the cookie-av.
  #
  #    Let delta-seconds be the attribute-value converted to an integer.
  #
  #    If delta-seconds is less than or equal to zero (0), let expiry-time
  #    be the earliest representable date and time.  Otherwise, let the
  #    expiry-time be the current date and time plus delta-seconds seconds.
  #
  #    Append an attribute to the cookie-attribute-list with an attribute-
  #    name of Max-Age and an attribute-value of expiry-time.
  # Integer.parse/1 accepts a leading "+", the RFC doesn't
  defp parse_attribute({"max-age", "+" <> _}, _request_url, _opts), do: nil

  defp parse_attribute({"max-age", val}, _request_url, opts) do
    case Integer.parse(val) do
      {seconds, ""} when seconds <= 0 ->
        {"Max-Age", earliest_expiry_time()}

      {seconds, ""} when seconds > 0 ->
        now = DateTime.utc_now()
        max_cookie_lifetime = max_cookie_lifetime(opts)

        # Compare before adding: on Elixir 1.17 to 1.19 DateTime.add/3 takes time
        # proportional to the resulting year, so a huge Max-Age would never finish
        if seconds < DateTime.diff(max_cookie_lifetime, now) do
          {"Max-Age", DateTime.add(now, seconds, :second)}
        else
          {"Max-Age", max_cookie_lifetime}
        end

      _ ->
        # invalid values are ignored
        nil
    end
  end

  # RFC6265bis, 5.6.3.  The Domain Attribute
  #
  #    If the attribute-name case-insensitively matches the string "Domain",
  #    the user agent MUST process the cookie-av as follows.
  #
  #    1.  Let cookie-domain be the attribute-value.
  #
  #    2.  If cookie-domain starts with %x2E ("."), let cookie-domain be
  #        cookie-domain without its leading %x2E (".").
  #
  #    3.  Convert the cookie-domain to lower case.
  #
  #    4.  Append an attribute to the cookie-attribute-list with an
  #        attribute-name of Domain and an attribute-value of cookie-domain.
  defp parse_attribute({"domain", val}, _request_url, _opts) do
    domain =
      case val do
        "." <> rest -> rest
        other -> other
      end

    # Non-ASCII domains have to be rejected, so they can't be turned into ASCII
    # ones, like the Kelvin sign into "k". They never match the canonicalized host.
    {"Domain", String.downcase(domain, :ascii)}
  end

  # 5.2.4.  The Path Attribute
  #
  #    If the attribute-name case-insensitively matches the string "Path",
  #    the user agent MUST process the cookie-av as follows.
  #
  #    If the attribute-value is empty or if the first character of the
  #    attribute-value is not %x2F ("/"):
  #
  #       Let cookie-path be the default-path.
  #
  #    Otherwise:
  #
  #       Let cookie-path be the attribute-value.
  #
  #    Append an attribute to the cookie-attribute-list with an attribute-
  #    name of Path and an attribute-value of cookie-path.
  #
  # The default-path is only filled in when setting the cookie's path, so that
  # it isn't computed for every Path attribute.
  defp parse_attribute({"path", val}, _request_url, _opts), do: {"Path", val}

  # 5.2.5.  The Secure Attribute
  #
  #    If the attribute-name case-insensitively matches the string "Secure",
  #    the user agent MUST append an attribute to the cookie-attribute-list
  #    with an attribute-name of Secure and an empty attribute-value.
  defp parse_attribute({"secure", _val}, _request_url, _opts) do
    {"Secure", ""}
  end

  # 5.2.6.  The HttpOnly Attribute
  #
  #    If the attribute-name case-insensitively matches the string
  #    "HttpOnly", the user agent MUST append an attribute to the cookie-
  #    attribute-list with an attribute-name of HttpOnly and an empty
  #    attribute-value.
  defp parse_attribute({"httponly", _val}, _request_url, _opts) do
    {"HttpOnly", ""}
  end

  # RFC6265bis, 5.6.7.  The SameSite Attribute
  #
  #    If the attribute-name case-insensitively matches the string
  #    "SameSite", the user agent MUST process the cookie-av as follows:
  #
  #    1.  Let enforcement be "Default".
  #
  #    2.  If cookie-av's attribute-value is a case-insensitive match for
  #        "None", set enforcement to "None".
  #
  #    3.  If cookie-av's attribute-value is a case-insensitive match for
  #        "Strict", set enforcement to "Strict".
  #
  #    4.  If cookie-av's attribute-value is a case-insensitive match for
  #        "Lax", set enforcement to "Lax".
  #
  #    5.  Append an attribute to the cookie-attribute-list with an
  #        attribute-name of "SameSite" and an attribute-value of
  #        enforcement.
  defp parse_attribute({"samesite", val}, _request_url, _opts) do
    enforcement =
      case String.downcase(val) do
        "none" -> :none
        "strict" -> :strict
        "lax" -> :lax
        _ -> :default
      end

    {"SameSite", enforcement}
  end

  # attributes with unrecognized attribute-names are ignored
  defp parse_attribute({_name, _val}, _request_url, _opts), do: nil

  # RFC 5234, appendix-B.1 defines whitespace (WSP) as
  # either a space (SP) or a horizontal tab (HTAB).
  # A regex takes quadratic time on long runs of whitespace inside the string.
  defp trim_wsp(<<char, rest::binary>>) when char in ~c" \t", do: trim_wsp(rest)
  defp trim_wsp(str), do: trim_trailing_wsp(str, byte_size(str))

  defp trim_trailing_wsp(str, size) when size > 0 and binary_part(str, size - 1, 1) in [" ", "\t"],
    do: trim_trailing_wsp(str, size - 1)

  # Copied so that a stored cookie doesn't keep the whole header in memory
  defp trim_trailing_wsp(str, size), do: str |> binary_part(0, size) |> :binary.copy()
end
