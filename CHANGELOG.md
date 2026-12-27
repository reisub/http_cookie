# Changelog
All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

Cookies are now handled according to [RFC6265bis](https://datatracker.ietf.org/doc/html/draft-ietf-httpbis-rfc6265bis-22), the upcoming replacement for RFC 6265.

### Security

- when a domain has more cookies than `:max_cookies_per_domain`, the ones that aren't `Secure` are evicted first, so an insecure origin can't push out the domain's `Secure` cookies by setting many others
- cookies whose `Domain` has become a public suffix since they were stored (e.g. in a persisted jar, after updating `public_sufx`) are no longer sent

### Changed

- cookies with `SameSite=None` are rejected with `:cookie_same_site_none_without_secure` unless they are also `Secure`
- cookies without a name (`foo` or `=foo`) are accepted and sent as just their value (`foo`), unless the value starts with `__Secure-` or `__Host-`
- cookies with neither a name nor a value are rejected with `:cookie_missing_name_and_value`, which replaces `:cookie_missing_name` and `:cookie_missing_value`
- cookies with more than 4096 bytes in the name and value together are rejected with `:cookie_exceeds_max_size`, even if `:max_cookie_size` is higher
- attributes with a value longer than 1024 bytes are ignored
- cookies expire after 400 days at most, later `Expires` and `Max-Age` values are reduced to that
- the obsolete `set-cookie2` header is ignored
- an empty `Domain` attribute overrides earlier ones instead of being ignored, so `Domain=example.com; Domain=` makes a host-only cookie
- jars and cookies persisted with an older version (e.g. with `:erlang.term_to_binary/1`) should be rebuilt: they still work, but lack the new `:same_site` field, so inspecting them shows the cookie values

### Added

- the `SameSite` attribute is stored in the new `:same_site` field as `:default`, `:none`, `:lax` or `:strict`. It doesn't affect which requests a cookie is sent with

### Fixed

- parts of an `Expires` date with too many digits are no longer cut short, so year-first dates like `2030 Jan 09 10:10:10` are read correctly instead of as 20 January 2009
- `Max-Age` values with a leading plus sign (e.g. `Max-Age=+60`) are ignored
- cookies with a non-ASCII `Domain` are always rejected, where a Kelvin sign (`K`) used to match a `k` in the request host
- a cookie that replaces an expired one no longer takes over its creation time, which put it too early in the `cookie` header

## [0.13.3] - 2026-12-28

### Security

- a `Domain` attribute with an emoji or a character like `©` followed by invalid UTF-8 no longer crashes the caller or `HttpCookie.Jar.Server`
- many small cookies set on a long URL, or a cookie with many empty `Path` attributes, no longer keep the caller or `HttpCookie.Jar.Server` busy for seconds
- an insecure response that sets many cookies no longer keeps the caller or `HttpCookie.Jar.Server` busy for up to a minute when the jar has thousands of `Secure` cookies
- cookies without a `Path` attribute are rejected with `:cookie_path_exceeds_max_size` if the path taken from the request URL is longer than 1024 bytes. Such cookies made every later response slow, for all sites
- request hosts longer than 1024 bytes are rejected, DNS names have at most 253 characters. Very long hosts could take seconds or hundreds of MB of memory
- with a raised `:max_cookie_size`, a `Max-Age` with more than a million digits no longer crashes the caller or `HttpCookie.Jar.Server`. Values longer than 8192 bytes are ignored
- a request URL with a path segment of about 10 MB no longer crashes the caller or `HttpCookie.Jar.Server` on Elixir 1.20, or gives cookies a wrong path on older versions

### Changed

- `HttpCookie.ReqPlugin` keeps cookies with non-ASCII characters in the jar, but no longer sends them. Req's default HTTP client refuses to send them over HTTP/1, so a cookie like `user=José` made every later request to the same site fail
- require `public_sufx` 0.10, which no longer raises on some invalid UTF-8

### Fixed

- cookies no longer keep the whole request URL in memory
- `HttpCookie.ReqPlugin` works with Req's `legacy_headers_as_lists` option
- the `HttpCookie.TeslaMiddleware` example and the typespecs of `HttpCookie.Jar.Server` match what the functions return, and headers are specified as a list of string tuples

## [0.13.2] - 2026-12-27

### Security

- `Expires` attributes without a year (e.g. `a=b; Expires=1 Jan 10:10:10`) are now ignored instead of crashing the caller or `HttpCookie.Jar.Server`
- a cookie set on a URL with a path over about 32 KB no longer makes later requests to the same host, or to other subdomains if it has a `Domain` attribute, crash the caller or `HttpCookie.Jar.Server`
- thousands of consecutive spaces or tabs in a `Set-Cookie` header no longer crash the caller or `HttpCookie.Jar.Server` on Elixir 1.20, or waste CPU time on older versions
- compare domains and paths without regexes, which could keep the caller or `HttpCookie.Jar.Server` busy for seconds when an insecure response set many cookies with a full jar

### Changed

- require `public_sufx` 0.9, which comes with a newer public suffix list

## [0.13.1] - 2026-12-27

### Security

- limit `Max-Age` to the latest representable expiry time (end of the year 9999), like `Expires`. On Elixir 1.17 to 1.19 a `Set-Cookie` header with a huge `Max-Age` could keep the caller or `HttpCookie.Jar.Server` busy practically forever
- `Domain`, `Max-Age` and `Expires` attributes without a value (e.g. `a=b; Domain`) are now ignored instead of crashing the caller or `HttpCookie.Jar.Server`

## [0.13.0] - 2026-11-19

### Security

- require `idna` 8.0, which rejects over-long labels in non-ASCII request hosts right away, where converting them to Punycode first could keep the CPU busy for seconds

### Changed

- non-ASCII request hosts with empty labels (e.g. `ö..com`), invalid `xn--` labels or more than 253 characters are now rejected

### Fixed

- non-ASCII request hosts are mapped with UTS #46 like browsers do, so hosts with full-width characters, ligatures or soft hyphens (e.g. `ｅｘａｍｐｌｅ.com`) get cookies instead of being rejected

## [0.12.0] - 2026-11-08

### Security

- `HttpCookie.ReqPlugin` no longer forwards the jar's `cookie` header to redirect targets or retries that the cookies don't match
- reject `Secure` cookies set from insecure origins, and don't let insecure origins overwrite existing `Secure` cookies (enforced by `HttpCookie.Jar.put_cookies_from_headers/3`, see the `HttpCookie.Jar.put_cookies/2` docs)
- enforce the `__Secure-` and `__Host-` cookie name prefixes
- domain cookies no longer replace host-only cookies with the same name and path, both are kept and sent like browsers do
- reject `Set-Cookie` headers containing control characters
- invalid request hosts no longer crash the caller or `HttpCookie.Jar.Server`
- remove domain entries left without cookies, so expired cookies can't grow the jar without bound
- require `public_sufx` 0.8, which recognizes public suffixes with a trailing dot and matches in linear time

### Changed

- dropped support for OTP 25, OTP 26 is now the minimum (required by `public_sufx` 0.8)
- host-only cookies are stored under the canonicalized request host, so cookies from hosts like `EXAMPLE.com` or `bücher.de` are now sent back
- the jar's internal storage key now includes the host-only flag, so jars persisted with an older version (e.g. with `:erlang.term_to_binary/1`) must be rebuilt, using them raises
- faster cookie handling: `HttpCookie.from_cookie_string/3` uses 34-61% fewer reductions and `HttpCookie.Jar.get_cookie_header_value/2` 72-91% fewer, since only non-ASCII hosts go through IDNA and the request host is canonicalized once per lookup instead of once per cookie

### Fixed

- cookies are now stored and sent for IPv6 literal hosts and hosts with underscores (e.g. Docker Compose service names), which used to raise

## [0.11.0] - 2026-07-28

### Changed

- support `req` 0.7.x after changes that landed in https://github.com/wojtekmach/req/pull/550 changed internals

## [0.10.1] - 2026-07-01

### Changed

- relaxed `req` dep to allow 0.5.x and 0.6.x

## [0.10.0] - 2026-05-10

### Changed

- dropped support for Elixir 1.14
- bumped `public_sufx` to 0.7.0

## [0.9.1] - 2026-01-28

### Fixed

- Warnings emitted by Elixir 1.20.0-rc.1 (thanks @GRoguelon!)

## [0.9.0] - 2025-04-27

### Added

- `HttpCookie.TeslaMiddleware` for easy integration with Tesla

## [0.8.1] - 2025-04-20

### Changed

- added support for Elixir 1.14 (thanks @adamwight!)
- bumped `public_sufx` to 0.6.0, now it no longer downloads the rules list on compilation

## [0.8.0] - 2025-04-10

### Changed

- switched out the optional dep on `axelson/publicsuffix-elixir` for [public_sufx](https://hex.pm/packages/public_sufx), a fork that's published on hex.pm
- removed the `:reject_public_suffixes` option, public suffixes are now always rejected to guard against 'supercookies'

## [0.7.0] - 2025-02-17

### Added
- `:max_cookies` and `:max_cookies_per_domain` options for `HttpCookie.Jar`
- `HttpCookie.ReqPlugin` for easy integration with Req

### Fixed
- Updating last access time

## [0.6.0] - 2024-01-23

### Added
- `HttpCookie.Jar` with basic functionality for a cookie jar
- Comprehensive IETF test suite

## [0.5.1] - 2024-01-20

### Added
- More typespecs

### Changed
- `nimble_parsec` is now a dev-only dependency

## [0.5.0] - 2024-01-16

### Added
- Initial release with core functionality: parsing Set-Cookie headers, URL matching logic
