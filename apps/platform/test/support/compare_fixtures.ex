defmodule TestSupport.CompareFixtures do
  @moduledoc false

  # Fixture pages for the compare lane's tests, the blog fixtures'
  # pattern: a throwaway content directory under tmp/ (gitignored) and
  # a valid page whose source each rule test breaks in one place.
  # Pure file work — no persistent_term — so lint tests ride it async;
  # loader tests restore the real page set on exit themselves.

  @doc "A fresh, empty content dir under tmp/ (gitignored)."
  @spec page_dir(String.t()) :: Path.t()
  def page_dir(tag) do
    dir =
      Path.join([
        File.cwd!(),
        "tmp",
        "compare-#{tag}-#{System.pid()}-#{System.unique_integer([:positive])}"
      ])

    # unique_integer restarts with each BEAM, so a new suite run can
    # land on a directory a previous run left behind - and stale
    # content (a broken.md, an extra page) would fail the setup's own
    # load! before the test body runs, or pass it with pages the test
    # never wrote. The OS pid in the name separates concurrent runs in
    # one checkout: each mixes from its own counter, and the pid
    # separates the roots before the counters can collide (the counter
    # still separates the tests of one run). The name is ours under
    # the gitignored tmp/, so clearing it first keeps every run's
    # start state clean.
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    dir
  end

  @doc """
  One valid comparison page's full source, threaded with `slug` and
  the right side's name — consistent across title, pair, feature-table
  columns, body headings, and the first FAQ question.
  """
  @spec page_source(String.t(), String.t()) :: String.t()
  def page_source(slug, right_name) do
    column = slugify_name(right_name)

    """
    ---
    title: "FluxVale vs #{right_name} - Managed Open-Source App Hosting Compared - FluxVale"
    description: "PikaPods alternatives, compared with FluxVale: catalog breadth, price, regions, agents, and which one fits."
    slug: #{slug}
    pair:
      left: {name: FluxVale, url: "https://fluxvale.com"}
      right: {name: #{right_name}, url: "https://www.example.com/"}
    verified: 2026-12-04
    sources:
      - {label: Pricing, url: "https://www.example.com/"}
    feature_table:
      groups:
        - name: The platform
          rows:
            - {feature: "Catalog size", fluxvale: "10", #{column}: "132"}
            - {feature: "Sleeps when idle", fluxvale: true, #{column}: false}
            - {feature: "Regions", fluxvale: "One", #{column}: "EU and US"}
        - name: Pricing
          rows:
            - {feature: "Billing model", fluxvale: "Flat rate", #{column}: "Resource-based"}
            - {feature: "Idle billing", fluxvale: "Storage only", #{column}: "Storage bills"}
            - {feature: "Welcome credit", fluxvale: "$3", #{column}: "$5"}
    further_reading:
      - {title: Pricing, description: "Flat monthly rates.", href: /pricing}
      - {title: App catalog, description: "Ten open-source apps.", href: /catalog}
    ---

    ## Where they overlap

    Both run a curated catalog of open-source apps.

    ## Where FluxVale differs

    **Sleep.** An idle app sleeps after an hour and wakes on the next visit.

    ## Where #{right_name} goes further

    #{right_name} lists more open-source apps.

    ## Which one fits

    **Choose FluxVale.** Choose it for apps that idle.

    **Choose #{right_name}.** Choose it for the catalog.

    ## Frequently asked questions

    ### What are the alternatives to #{right_name}?

    FluxVale is the alternative compared on this page.

    ### Does #{right_name} have SSH access?

    No SSH is documented. SFTP covers files.

    ### What happens to a paused pod on each service?

    A paused pod stops CPU and memory charges.

    ### Can I move my apps from #{right_name} to FluxVale?

    The data is yours on both services.
    """
  end

  defp slugify_name(name) do
    name
    |> String.downcase()
    |> String.replace(" ", "-")
  end

  @doc "Writes one valid page named `slug`.md (or `filename`), returning its path."
  @spec write_page!(Path.t(), String.t(), String.t(), String.t() | nil) :: Path.t()
  def write_page!(dir, slug, right_name \\ "PikaPods", filename \\ nil) do
    path = Path.join(dir, (filename || slug) <> ".md")
    File.write!(path, page_source(slug, right_name))
    path
  end

  @doc "One find-and-replace over a page's source — how rule tests break it."
  @spec break(String.t(), String.t(), String.t()) :: String.t()
  def break(source, find, replace), do: String.replace(source, find, replace)

  @doc "Writes a page source under `dir` as `name`."
  @spec write_source!(Path.t(), String.t(), String.t()) :: :ok
  def write_source!(dir, name, source) do
    path = Path.join(dir, name)
    File.write!(path, source)
  end
end
