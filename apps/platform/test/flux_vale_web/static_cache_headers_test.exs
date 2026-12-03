defmodule FluxValeWeb.StaticCacheHeadersTest do
  # The subject is the endpoint's static plug configuration, so the
  # probes go through the whole endpoint pipeline against real files.
  use FluxValeWeb.ConnCase, async: true

  # priv/static/assets is build output (gitignored), so no built bundle
  # is guaranteed to exist under a hashed name when the suite runs. The
  # probe writes a stand-in under the hashed prefix and removes it on
  # exit, which pins the header for everything that plug serves.
  @probe_name "cache-header-probe.css"
  @probe_body "body{color:inherit}\n"

  setup do
    assets_dir =
      Path.join([Application.app_dir(:flux_vale), "priv", "static", "assets"])

    File.mkdir_p!(assets_dir)
    probe = Path.join(assets_dir, @probe_name)
    File.write!(probe, @probe_body)
    on_exit(fn -> File.rm(probe) end)

    :ok
  end

  test "hashed asset prefixes serve with a year of immutable caching" do
    conn = get(build_conn(), "/assets/#{@probe_name}")

    assert conn.status == 200
    assert conn.resp_body == @probe_body

    assert get_resp_header(conn, "cache-control") == [
             "public, max-age=31536000, immutable"
           ]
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
