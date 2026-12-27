defmodule HttpCookieTest do
  use ExUnit.Case, async: true

  import HttpCookie.Parser, only: [latest_expiry_time: 0]

  alias HttpCookie

  describe "from_cookie_string/2" do
    test "sets expiry_time and persistent? flag" do
      latest_expiry_time = latest_expiry_time()

      assert %{
               expiry_time: _expiry_time,
               persistent?: true
             } = parse("foo=bar; Expires=Sun, 31-Dec-2045 16:17:18 GMT")

      assert %{
               expiry_time: expiry_time,
               persistent?: true
             } = parse("foo=bar; Max-Age=3610")

      assert DateTime.diff(expiry_time, DateTime.utc_now(), :minute) == 60

      assert %{
               expiry_time: ^latest_expiry_time,
               persistent?: false
             } = parse("foo=bar")
    end

    # Without the limit, 25 or more digits never finish on Elixir 1.17 to 1.19
    @tag timeout: 5_000
    test "limits Max-Age to 400 days" do
      for max_age <- ["34560001" | Enum.map([12, 25, 1_024], &String.duplicate("9", &1))] do
        assert %{expiry_time: expiry_time, persistent?: true} =
                 parse("foo=bar; Max-Age=#{max_age}")

        assert_in_delta DateTime.diff(expiry_time, DateTime.utc_now()), 34_560_000, 5
      end
    end

    test "ignores a Max-Age that's too long to be converted" do
      str = "foo=bar; Max-Age=" <> String.duplicate("9", 2_000_000)

      assert {:ok, %{persistent?: false}} =
               HttpCookie.from_cookie_string(str, URI.parse("https://example.com"), max_cookie_size: :infinity)
    end

    test "ignores invalid Max-Age values" do
      for max_age <- ["+60", "+0", "--1", "-", "1.5", "60s", "abc"] do
        assert %{persistent?: false} = parse("foo=bar; Max-Age=#{max_age}")
      end
    end

    test "treats attributes without a value as empty" do
      latest_expiry_time = latest_expiry_time()

      for attribute <- ["Domain", "Max-Age", "Expires", "Path"], suffix <- ["", "="] do
        assert %{
                 domain: "example.com",
                 host_only?: true,
                 path: "/",
                 expiry_time: ^latest_expiry_time,
                 persistent?: false
               } = parse("foo=bar; #{attribute}#{suffix}")
      end
    end

    test "sets domain and host_only? flag" do
      url = "https://sub.example.com"

      assert %{
               domain: "example.com",
               host_only?: false
             } = parse("foo=bar; Domain=example.com", url)

      assert %{
               domain: "sub.example.com",
               host_only?: true
             } = parse("foo=bar", url)
    end

    test "uses the last Domain attribute, even if it's empty" do
      url = "https://sub.example.com"

      for domain <- ["", "."] do
        assert %{domain: "sub.example.com", host_only?: true} =
                 parse("foo=bar; Domain=example.com; Domain=#{domain}", url)

        assert %{domain: "example.com", host_only?: false} =
                 parse("foo=bar; Domain=#{domain}; Domain=example.com", url)
      end
    end

    test "rejects non-ASCII domains" do
      # the second one contains a Kelvin sign, which lower-cases to "k"
      for {domain, url} <- [{"bücher.de", "https://bücher.de"}, {"boo\u212A.com", "https://book.com"}] do
        assert {:error, :cookie_domain_mismatch} =
                 HttpCookie.from_cookie_string("foo=bar; Domain=#{domain}", URI.parse(url))
      end
    end

    test "sets path" do
      assert %{
               path: "/some/path/"
             } = parse("foo=bar; Path=/some/path/")

      assert %{
               path: "/"
             } = parse("foo=bar")

      for attributes <- ["Path", "Path=", "Path=b", "Path=/x; Path=b"] do
        assert %{path: "/a"} = parse("foo=bar; #{attributes}", "https://example.com/a/c")
      end
    end

    test "limits the path taken from the request URL" do
      path = "/" <> String.duplicate("a", 1_023)
      assert %{path: ^path} = parse("foo=bar", "https://example.com#{path}/b")

      # only the path is kept in memory, not the whole URL
      %{path: path} = parse("foo=bar", "https://example.com#{path}/b?#{path}")
      assert :binary.referenced_byte_size(path) == 1_024

      for opts <- [[], [max_cookie_size: :infinity]] do
        url = URI.parse("https://example.com#{path}a/b")
        assert {:error, :cookie_path_exceeds_max_size} = HttpCookie.from_cookie_string("foo=bar", url, opts)
        assert {:ok, %{path: "/"}} = HttpCookie.from_cookie_string("foo=bar; Path=/", url, opts)
      end
    end

    test "sets secure_only? flag" do
      assert %{secure_only?: true} = parse("foo=bar; Secure")
      assert %{secure_only?: false} = parse("foo=bar")
    end

    test "rejects Secure cookies from insecure origins" do
      assert {:error, :cookie_secure_from_insecure_origin} =
               HttpCookie.from_cookie_string("foo=bar; Secure", URI.parse("http://example.com"))
    end

    test "enforces __Secure- and __Host- prefixes" do
      for {str, url} <- [
            {"__Secure-a=1", "https://example.com"},
            {"__sEcUrE-a=1", "https://example.com"},
            {"__Secure-a=1; Secure", "http://example.com"},
            {"__Host-a=1; Path=/", "https://example.com"},
            {"__Host-a=1; Secure", "https://example.com"},
            {"__host-a=1; Secure", "https://example.com/foo/bar"},
            {"__Host-a=1; Secure; Path=/foo", "https://example.com"},
            {"__Host-a=1; Secure; Path=/; Domain=example.com", "https://example.com"}
          ] do
        assert {:error, _} = HttpCookie.from_cookie_string(str, URI.parse(url))
      end

      assert %{name: "__Secure-a"} = parse("__Secure-a=1; Secure")
      assert %{name: "__Host-a", host_only?: true} = parse("__Host-a=1; Secure; Path=/")
      assert %{name: "__Host-a", host_only?: true} = parse("__Host-a=1; Secure; Path=/; Domain=")
    end

    test "parses cookies without a name" do
      for str <- ["foo", "=foo", " = foo ; Path=/"] do
        assert %{name: "", value: "foo"} = parse(str)
      end

      assert %{name: "", value: "=a=b"} = parse("==a=b")
      assert %{name: "foo", value: ""} = parse("foo=")
    end

    test "rejects cookies without a name and a value" do
      for str <- ["", " ", "=", " = ", "; Path=/"] do
        assert {:error, :cookie_missing_name_and_value} =
                 HttpCookie.from_cookie_string(str, URI.parse("https://example.com"))
      end
    end

    test "rejects cookies without a name that look like they have a prefix" do
      for str <- ["=__Secure-a=1", "=__Host-a=1", "=__sEcUrE-a=1; Secure", "__host-a", "__Secure-"] do
        assert {:error, :cookie_invalid_prefix} =
                 HttpCookie.from_cookie_string(str, URI.parse("https://example.com"))
      end

      assert %{value: "a__Host-b"} = parse("=a__Host-b")
      assert %{value: "__Host"} = parse("=__Host")
    end

    test "rejects control characters" do
      for str <- ["a=b\r\nX-Injected: yes", "a=b\rc", "a=\0", "a\x01=b", "a=b\x7F", "a=b; Path=/\n"] do
        assert {:error, :cookie_invalid_characters} =
                 HttpCookie.from_cookie_string(str, URI.parse("https://example.com"))
      end

      assert %{value: "b\tc"} = parse("a=b\tc")
    end

    test "trims whitespace around names and values" do
      assert %{name: "a b", value: "c \t d", path: "/x y"} = parse(" \ta b\t = \tc \t d\t ;\t Path\t=\t /x y \t")
      assert %{value: ""} = parse("a= \t ")

      # only the value is kept in memory, not the whole header
      %{value: value} = parse("a=#{String.duplicate("x", 100)}; Comment=#{String.duplicate("x", 1_000)}")
      assert :binary.referenced_byte_size(value) == 100
    end

    test "handles long runs of whitespace" do
      str = "a=x" <> String.duplicate(" ", 8_000) <> "x"

      assert {:error, :cookie_exceeds_max_size} =
               HttpCookie.from_cookie_string(str, URI.parse("https://example.com"))
    end

    test "sets http_only? flag" do
      assert %{http_only?: true} = parse("foo=bar; HttpOnly")
      assert %{http_only?: false} = parse("foo=bar")
    end

    test "sets same_site" do
      for {attributes, same_site} <- [
            {"", :default},
            {"; SameSite", :default},
            {"; SameSite=whatever", :default},
            {"; SameSite=Lax", :lax},
            {"; samesite=STRICT", :strict},
            {"; SameSite=None; Secure", :none},
            {"; SameSite=Strict; SameSite=Lax", :lax},
            {"; SameSite=None; SameSite=whatever", :default}
          ] do
        assert %{same_site: ^same_site} = parse("foo=bar" <> attributes)
      end
    end

    test "rejects SameSite=None cookies that aren't Secure" do
      assert {:error, :cookie_same_site_none_without_secure} =
               HttpCookie.from_cookie_string("foo=bar; SameSite=None", URI.parse("https://example.com"))
    end

    test "rejects 'supercookies'" do
      url = URI.parse("https://example.co.uk")

      assert {:error, :cookie_domain_public_suffix} =
               HttpCookie.from_cookie_string("foo=bar; Domain=co.uk", url)
    end

    test "rejects Domain attributes with invalid UTF-8" do
      url = URI.parse("https://example.com")

      # an emoji before the invalid byte used to raise
      for domain <- ["\xFF", "example\xFF.com", "\u{1F468}\xFF", "\u{1F468}\xFF.example.com"] do
        assert {:error, :cookie_domain_mismatch} =
                 HttpCookie.from_cookie_string("foo=bar; Domain=" <> domain, url)
      end
    end

    test "parses netscape style pre-RFC cookie" do
      set_cookie_header = ~s(foo="bar"; Version="1"; Path="/acme")

      # RFC 6265 doesn't include support for pre-RFC semantics,
      # but the cookies should still succeed parsing
      assert %{
               name: "foo",
               value: ~s("bar"),
               domain: "example.com",
               path: "/"
             } = parse(set_cookie_header)
    end

    test "parses RFC 2109 cookie" do
      set_cookie_header =
        ~s(foo=bar; Version="1"; Max-Age=3600; Path=/home; Domain=example.com; Comment=christmas cracker)

      assert %{
               name: "foo",
               value: "bar",
               domain: "example.com",
               path: "/home"
             } = parse(set_cookie_header)
    end

    test "parses RFC 2965 cookie" do
      set_cookie_header =
        ~s(foo=bar; Version="1"; Max-Age=3600; Path=/home; Domain=example.com; Port="443"; Discard)

      # RFC 6265 doesn't include support for RFC 2965 "Discard" property,
      # so the cookie isn't discarded
      assert %{
               name: "foo",
               value: "bar",
               domain: "example.com",
               path: "/home"
             } = parse(set_cookie_header)
    end

    test "enforces cookie size limit" do
      url = URI.parse("https://example.com")

      littany_against_fear =
        """
        I must not fear. Fear is the mind-killer. Fear is the little-death that brings total obliteration. I will face my fear. I will permit it to pass over me and through me. And when it has gone past I will turn the inner eye to see its path. Where the fear has gone there will be nothing. Only I will remain.
        """
        |> String.trim()

      huge_str =
        littany_against_fear
        |> Stream.duplicate(27)
        |> Enum.join(" ")
        |> String.split(" ")
        |> Enum.chunk_every(2)
        |> Enum.map_join("; ", fn
          [k, v] -> "#{k}=#{v}"
          [k] -> "#{k}"
        end)

      assert {:error, :cookie_exceeds_max_size} =
               HttpCookie.from_cookie_string(String.slice(huge_str, 0, 8193), url)

      assert {:ok, _} =
               HttpCookie.from_cookie_string(String.slice(huge_str, 0, 8192), url)

      assert {:ok, _} =
               HttpCookie.from_cookie_string(
                 String.slice(huge_str, 0, 8193),
                 url,
                 max_cookie_size: :infinity
               )

      assert {:error, :cookie_exceeds_max_size} =
               HttpCookie.from_cookie_string(
                 String.slice(huge_str, 0, 100),
                 url,
                 max_cookie_size: 99
               )

      assert {:ok, _} =
               HttpCookie.from_cookie_string(
                 String.slice(huge_str, 0, 99),
                 url,
                 max_cookie_size: 99
               )
    end

    test "limits the name and the value to 4096 bytes together" do
      url = URI.parse("https://example.com")
      x = &String.duplicate("x", &1)

      for str <- ["a=" <> x.(4095), x.(4096) <> "=", x.(4096), "a=  " <> x.(4095) <> "  ; Path=/"] do
        assert {:ok, _} = HttpCookie.from_cookie_string(str, url)
      end

      # "é" takes two bytes
      for str <- ["a=" <> x.(4096), x.(4096) <> "=a", x.(4097), "=" <> x.(4097), "a=" <> String.duplicate("é", 2048)] do
        assert {:error, :cookie_exceeds_max_size} =
                 HttpCookie.from_cookie_string(str, url, max_cookie_size: :infinity)
      end
    end

    test "ignores attributes with a value over 1024 bytes" do
      longest_path = "/" <> String.duplicate("x", 1023)

      assert %{path: ^longest_path} = parse("foo=bar; Path=#{longest_path}")
      assert %{path: "/"} = parse("foo=bar; Path=#{longest_path}x")
      assert %{path: "/a"} = parse("foo=bar; Path=/a; Path=#{longest_path}x")
      assert %{path: "/"} = parse("foo=bar; Path=/#{String.duplicate("é", 512)}")
      assert %{secure_only?: false} = parse("foo=bar; Secure=#{String.duplicate("x", 1025)}")

      assert %{domain: "example.com", host_only?: true} =
               parse("foo=bar; Domain=#{String.duplicate("x", 1021)}.com")

      assert %{persistent?: true} = parse("foo=bar; Max-Age=#{String.duplicate("9", 1024)}")
      assert %{persistent?: false} = parse("foo=bar; Max-Age=#{String.duplicate("9", 1025)}")
    end

    test "enforces max cookie lifetime" do
      set_cookie_header_with_max_age = ~s(foo=bar; Max-Age=34560010)

      assert %{expiry_time: expiry_time} = parse(set_cookie_header_with_max_age)
      assert DateTime.diff(expiry_time, DateTime.utc_now(), :second) <= 34_560_000

      set_cookie_header_with_expires = ~s(foo=bar; Expires=Thu, 31-Dec-2099 16:17:18 GMT)

      assert %{expiry_time: expiry_time} = parse(set_cookie_header_with_expires)
      assert DateTime.diff(expiry_time, DateTime.utc_now(), :second) <= 34_560_000
    end
  end

  describe "from_cookie_string/2 validates options" do
    test "allows valid options" do
      assert :ok = parse_opts(max_cookie_size: :infinity)
      assert :ok = parse_opts(max_cookie_size: 1_000)
    end

    test "raises on unknown option" do
      assert_raise ArgumentError, "[HttpCookie] invalid option :hammer_time", fn ->
        parse_opts(hammer_time: true)
      end
    end

    test "raises on invalid values" do
      assert_raise ArgumentError,
                   "[HttpCookie] invalid value for :max_cookie_size option: -1\n\n expected :infinity or an integer >= 0",
                   fn ->
                     parse_opts(max_cookie_size: -1)
                   end

      assert_raise ArgumentError,
                   "[HttpCookie] invalid value for :max_cookie_size option: false\n\n expected :infinity or an integer >= 0",
                   fn -> parse_opts(max_cookie_size: false) end

      assert_raise ArgumentError,
                   "[HttpCookie] invalid value for :max_cookie_size option: %{what: :now}\n\n expected :infinity or an integer >= 0",
                   fn -> parse_opts(max_cookie_size: %{what: :now}) end
    end
  end

  describe "matches_url?/2" do
    test "for host only cookie" do
      cookie = parse("foo=bar")

      assert HttpCookie.matches_url?(cookie, URI.parse("https://example.com"))
      refute HttpCookie.matches_url?(cookie, URI.parse("https://sub.example.com"))
      refute HttpCookie.matches_url?(cookie, URI.parse("https://subexample.com"))
    end

    test "for domain cookie" do
      cookie = parse("foo=bar; Domain=example.com")

      assert HttpCookie.matches_url?(cookie, URI.parse("https://example.com"))
      assert HttpCookie.matches_url?(cookie, URI.parse("https://sub.example.com"))
      refute HttpCookie.matches_url?(cookie, URI.parse("https://subexample.com"))
    end

    test "for cookie with a domain that became a public suffix" do
      cookie = %{parse("foo=bar; Domain=example.com") | domain: "co.uk"}

      refute HttpCookie.matches_url?(cookie, URI.parse("https://example.co.uk"))
      refute HttpCookie.matches_url?(cookie, URI.parse("https://co.uk"))
      assert HttpCookie.matches_url?(%{cookie | host_only?: true}, URI.parse("https://co.uk"))
    end

    test "for secure cookie" do
      cookie = parse("foo=bar; Secure")

      assert HttpCookie.matches_url?(cookie, URI.parse("https://example.com"))
      refute HttpCookie.matches_url?(cookie, URI.parse("http://example.com"))
    end

    test "for path cookie" do
      cookie = parse("foo=bar; Path=/some/path")

      assert HttpCookie.matches_url?(cookie, URI.parse("https://example.com/some/path"))
      refute HttpCookie.matches_url?(cookie, URI.parse("https://example.com/some"))
      refute HttpCookie.matches_url?(cookie, URI.parse("https://example.com/some/other"))
      refute HttpCookie.matches_url?(cookie, URI.parse("https://example.com/other"))
    end

    test "for secure host only path cookie" do
      cookie = parse("foo=bar; Path=/some/path; Secure")

      assert HttpCookie.matches_url?(cookie, URI.parse("https://example.com/some/path"))
      refute HttpCookie.matches_url?(cookie, URI.parse("https://example.com/other"))
      refute HttpCookie.matches_url?(cookie, URI.parse("http://example.com/some/path"))
      refute HttpCookie.matches_url?(cookie, URI.parse("https://sub.example.com/some/path"))
    end
  end

  test "to_header_value/1" do
    cookie = parse("foo=bar; Domain=example.com")
    assert HttpCookie.to_header_value(cookie) == "foo=bar"

    assert "foo=" |> parse() |> HttpCookie.to_header_value() == "foo="
    assert "=foo" |> parse() |> HttpCookie.to_header_value() == "foo"
  end

  test "expired?/2" do
    cookie = parse("foo=bar; Max-Age=3600")

    in_one_hour =
      DateTime.utc_now()
      |> DateTime.add(3_600, :second)

    refute HttpCookie.expired?(cookie)
    refute HttpCookie.expired?(cookie, DateTime.add(in_one_hour, -1, :second))
    assert HttpCookie.expired?(cookie, in_one_hour)
  end

  defp parse(set_cookie_header, url \\ "https://example.com") do
    assert {:ok, cookie} = HttpCookie.from_cookie_string(set_cookie_header, URI.parse(url))
    cookie
  end

  defp parse_opts(opts) do
    url = URI.parse("https://example.com")
    {:ok, _cookie} = HttpCookie.from_cookie_string("foo=bar", url, opts)
    :ok
  end
end
