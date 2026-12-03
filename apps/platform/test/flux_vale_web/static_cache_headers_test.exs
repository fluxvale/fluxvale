defmodule FluxValeWeb.StaticCacheHeadersTest do
  # The subject is the endpoint's static cache-header decision, so the
  # probes go through the whole endpoint pipeline against real files.
  # The test environment has code_reloading? false, so this suite
  # exercises the production arm, where the scoped immutable plug is
  # compiled in. The development arm (the same plug compiled out under
  # code_reloading?) cannot run here: the plug list is compile-static
  # and code_reloading? is true only under the dev configuration, so
  # that arm is gated in the endpoint by the same compile-time flag the
  # file already uses for gzip and raise_on_missing_only.
  use FluxValeWeb.ConnCase, async: true

  # priv/static/assets is build output (gitignored), so no built bundle
  # is guaranteed to exist when the suite runs. The digested probe
  # writes a stand-in carrying a real digest shape (stem plus hyphen
  # and 32 hex characters) and removes it on exit. The plain probe for
  # app.js restores the built bytes it may have found on disk.
  @digested_probe_name "app-deadbeefdeadbeefdeadbeefdeadbeef.css"
  @probe_body "body{color:inherit}\n"

  setup do
    assets_dir =
      Path.join([Application.app_dir(:flux_vale), "priv", "static", "assets"])

    File.mkdir_p!(assets_dir)
    digested_probe = Path.join([assets_dir, "css", @digested_probe_name])
    digested_dir = Path.dirname(digested_probe)
    File.mkdir_p!(digested_dir)
    File.write!(digested_probe, @probe_body)
    on_exit(fn -> File.rm(digested_probe) end)

    :ok
  end

  test "a digested bundle name serves with a year of immutable caching" do
    conn = get(build_conn(), "/assets/css/#{@digested_probe_name}")

    assert conn.status == 200
    assert conn.resp_body == @probe_body

    assert get_resp_header(conn, "cache-control") == [
             "public, max-age=31536000, immutable"
           ]
  end

  test "the plain bundle name keeps the etag revalidation header" do
    app_js =
      Path.join([
        Application.app_dir(:flux_vale),
        "priv",
        "static",
        "assets",
        "js",
        "app.js"
      ])

    plain_dir = Path.dirname(app_js)
    File.mkdir_p!(plain_dir)
    original = if File.exists?(app_js), do: File.read!(app_js)
    File.write!(app_js, "console.log('cache header probe')\n")

    on_exit(fn ->
      if original, do: File.write!(app_js, original), else: File.rm(app_js)
    end)

    conn = get(build_conn(), "/assets/js/app.js")

    assert conn.status == 200
    assert get_resp_header(conn, "cache-control") == ["public"]
  end

  test "a plain vendored font name keeps the etag revalidation header" do
    conn = get(build_conn(), "/fonts/geist-latin-wght-normal.woff2")

    assert conn.status == 200
    assert get_resp_header(conn, "cache-control") == ["public"]
  end

  test "data-referenced images keep the etag revalidation header" do
    # The origin header is the plug's etag default. Browsers see
    # max-age=14400 on top of it because Cloudflare's browser cache TTL
    # rewrites the header in front of the origin.
    conn = get(build_conn(), "/images/catalog/linkwarden/icon.png")

    assert conn.status == 200
    assert get_resp_header(conn, "cache-control") == ["public"]
  end
end
