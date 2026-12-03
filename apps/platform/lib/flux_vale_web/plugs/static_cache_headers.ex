defmodule FluxValeWeb.Plugs.StaticCacheHeaders do
  @moduledoc """
  Cache-control decision for the endpoint's hashed-asset static plug.

  mix phx.digest writes name-<hash>.ext beside every plain-named file
  in the release build, and only a digested name may cache for a year,
  immutable: the plain names rewrite in place (esbuild watch on the
  bundles, in-place updates of the vendored fonts). plug 1.20.4 has no
  per-path cache option and `:only_matching` matches the first path
  segment only, so the decision rides the static plug's `:headers`
  hook, which receives the conn and merges over the etag default on
  served responses. A name outside the prefixes keeps the etag
  default, which is the fail-safe for anything new (#962).
  """
  @immutable [{"cache-control", "public, max-age=31536000, immutable"}]

  # The digested-name prefixes of the files the release ships, each
  # stem with its trailing hyphen so the plain names next to the
  # digested ones never match (list verified against mix assets.deploy
  # output and priv/static/cache_manifest.json).
  @digested_prefixes ~w(
    assets/css/app-
    assets/js/app-
    fonts/geist-latin-wght-normal-
    fonts/instrument-serif-latin-400-normal-
    fonts/jetbrains-mono-latin-wght-normal-
  )

  @spec headers(Plug.Conn.t()) :: [{String.t(), String.t()}]
  def headers(%Plug.Conn{request_path: "/" <> path}) do
    if Enum.any?(@digested_prefixes, &String.starts_with?(path, &1)) do
      @immutable
    else
      []
    end
  end
end
