defmodule FluxValeWeb.CompareControllerTest do
  @moduledoc false

  # The comparison pages' SSR surface (#992, ADR-0044 Am. 3): the
  # index, the page (template + JSON-LD + head), the .md arm, the
  # 404s, and the sitemap / llms.txt rows the vehicle feeds.

  # async: false — the compare lane rides :persistent_term (global
  # state); the fixtures replace it and restore the real content set
  # on exit.
  use FluxValeWeb.ConnCase, async: false

  import TestSupport.CompareFixtures

  alias FluxVale.Compare
  alias FluxVale.Compare.Loader
  alias FluxValeWeb.Discussions

  setup context do
    dir = page_dir(context.test)
    write_page!(dir, "pikapods")

    Loader.load!(dir)
    on_exit(fn -> Loader.load!() end)
    {:ok, dir: dir}
  end

  # The fixture page's title, verbatim — the head's <title> must ride
  # it untouched (the lane's amended title rule: complete as authored,
  # no site suffix).
  @fixture_title "FluxVale vs PikaPods - Managed Open-Source App Hosting Compared - FluxVale"

  @fixture_description "PikaPods alternatives, compared with FluxVale: catalog breadth, price, regions, agents, and which one fits."

  # The index's meta description — CompareController.description/0,
  # the same string the llms.txt Comparisons section's index line reads.
  @index_description "How FluxVale compares with other managed open-source app hosts, feature by feature, every page verified against their own pages."

  describe "GET /compare" do
    test "renders the index shape: heading, the page list, the SEO head", %{conn: conn} do
      conn = get(conn, ~p"/compare")
      html = html_response(conn, 200)

      # The Umami index shape: display heading over the page list.
      assert html =~ "How FluxVale compares</h1>"
      assert html =~ "App comparisons"

      # The list rows: pair, title, description, verified date, and
      # the link to the page.
      assert html =~ "FluxVale vs PikaPods"
      assert html =~ @fixture_title
      assert html =~ @fixture_description
      assert html =~ "Last verified December 2026."
      assert html =~ ~s(href="/compare/pikapods")

      # The head: branded title, canonical, the family card.
      assert html =~ "How FluxVale compares · FluxVale</title>"
      assert html =~ ~s(rel="canonical" href="https://fluxvale.com/compare">)

      assert html =~
               ~s(property="og:image" content="https://fluxvale.com/images/og/comparisons.png">)

      # No markdown alternate on the index — it is a per-page link.
      refute html =~ ~s(type="text/markdown")
    end
  end

  describe "GET /compare/pikapods" do
    test "renders the reference sections top to bottom", %{conn: conn} do
      conn = get(conn, ~p"/compare/pikapods")
      html = html_response(conn, 200)

      assert conn.status == 200

      # 1. The visible crumb: Home / Comparisons / the pair.
      assert html =~ "Home</a>"
      assert html =~ ~s(<a href="/compare">Comparisons</a>)
      assert html =~ "FluxVale vs PikaPods</span>"

      # 2. The hero: the pair on the eyebrow, the thesis as the H1,
      # the description as the muted summary, the button pair with
      # its measurable primary.
      assert html =~ "FluxVale vs. PikaPods"
      assert html =~ "Managed hosting for open-source apps, compared</h1>"
      assert html =~ @fixture_description
      assert html =~ ~s(data-testid="hero-get-started")
      assert html =~ ~s(data-testid="hero-browse-catalog")

      # The measurable CTA: the event rides BOTH Get started buttons
      # (hero and band) — the funnel's compare link.
      assert length(Regex.scan(~r/data-umami-event="compare get started clicked"/, html)) == 2
      assert html =~ ~s(href="/catalog")

      # 3. The feature table: side names, a group caption, string and
      # check/cross cells.
      assert html =~ "Feature comparison</h2>"
      assert html =~ "The platform"
      assert Regex.run(~r{>\s*PikaPods\s*</th>}, html) != nil
      assert Regex.run(~r/class="hero-check[^"]*text-success"/, html) != nil
      assert Regex.run(~r/class="hero-x-mark[^"]*text-danger"/, html) != nil
      assert html =~ "EU and US"

      # 4. The verified line: a visible Month YYYY, and the last
      # words linking the Discussions seam.
      assert html =~ "Last verified December 2026."
      assert html =~ "Spot something out of date?"
      assert html =~ Discussions.url()

      # 5. The prose sections, riding the loader's render (mdex adds
      # the heading anchors inside the h2, so the ids pin the sections).
      assert html =~ ~s(id="where-they-overlap">Where they overlap)
      assert html =~ ~s(id="where-fluxvale-differs">Where FluxVale differs)
      assert html =~ ~s(id="where-pikapods-goes-further">Where PikaPods goes further)
      assert html =~ ~s(id="which-one-fits">Which one fits)

      # 6. The FAQ: the template's heading over the accordion of the
      # page's items.
      assert html =~ "Frequently asked questions</h2>"
      assert html =~ "What are the alternatives to PikaPods?"

      # 7. Ready to switch? — the two further-reading cards.
      assert html =~ "Ready to switch?</h2>"
      assert html =~ "Read more"
      assert html =~ ~s(href="/pricing")
      assert html =~ ~s(href="/catalog")

      # 8. Also compare: zero other pages in the fixture set, so the
      # section stays out (no lone pill, no dead heading).
      refute html =~ "Also compare"

      # 9. The closing band with the same measurable CTA.
      assert html =~ "Run your apps on FluxVale.</p>"

      assert html =~
               ~s(data-testid="band-get-started" data-umami-event="compare get started clicked")
    end

    test "the title is the frontmatter title verbatim, the head carries canonical, the family card, and the markdown alternate",
         %{
           conn: conn
         } do
      html = html_response(get(conn, ~p"/compare/pikapods"), 200)

      assert [_match, title] = Regex.run(~r{<title[^>]*>(.*)</title>}s, html)
      assert title == @fixture_title
      refute title =~ "· FluxVale</title>"

      assert html =~ ~s(rel="canonical" href="https://fluxvale.com/compare/pikapods">)

      assert html =~
               ~s(property="og:image" content="https://fluxvale.com/images/og/comparisons.png">)

      assert html =~
               ~s(rel="alternate" type="text/markdown" href="https://fluxvale.com/compare/pikapods.md">)
    end

    test "the FAQPage JSON-LD mirrors the rendered accordion, the BreadcrumbList mirrors the visible crumb",
         %{
           conn: conn
         } do
      html = html_response(get(conn, ~p"/compare/pikapods"), 200)
      page = Compare.get("pikapods")

      assert [_faq_match, faq_encoded] =
               Regex.run(~r/id="ld-json-compare-faq">(.*?)<\/script>/s, html)

      faq_data = Jason.decode!(faq_encoded)
      assert faq_data["@type"] == "FAQPage"

      # The mirror, not just non-emptiness: the JSON questions are the
      # rendered rows, same order — struct facts and rendered facts
      # together pin both sides of the seam.
      json_questions = Enum.map(faq_data["mainEntity"], & &1["name"])
      assert json_questions == Enum.map(page.faq, & &1.question)
      assert Enum.map(json_questions, &html_escape/1) == visible_faq_questions(html)

      assert Enum.all?(faq_data["mainEntity"], fn item ->
               item["acceptedAnswer"]["@type"] == "Answer" and
                 item["acceptedAnswer"]["text"] in Enum.map(page.faq, & &1.answer_text)
             end)

      assert [_crumb_match, crumb_encoded] =
               Regex.run(~r/id="ld-json-compare-breadcrumb">(.*?)<\/script>/s, html)

      crumb_data = Jason.decode!(crumb_encoded)
      assert crumb_data["@type"] == "BreadcrumbList"

      assert Enum.map(crumb_data["itemListElement"], & &1["name"]) == [
               "Home",
               "Comparisons",
               "FluxVale vs PikaPods"
             ]

      assert Enum.map(crumb_data["itemListElement"], & &1["item"]) == [
               "https://fluxvale.com/",
               "https://fluxvale.com/compare",
               "https://fluxvale.com/compare/pikapods"
             ]
    end

    test "no typed FluxVale price renders — every $-figure in the HTML is page content", %{
      conn: conn
    } do
      html = html_response(get(conn, ~p"/compare/pikapods"), 200)
      source = File.read!(Compare.get("pikapods").source_path)

      # The competitor's own numbers ride the content; a typed
      # FluxVale price would add a $-figure the source does not carry.
      html_figures = price_set(html)
      source_figures = price_set(source)

      assert MapSet.subset?(html_figures, source_figures)
      assert "$5" in MapSet.to_list(html_figures)

      # #1010: the welcome credit renders as our own amount, typed in
      # the source and pinned to the account setting by the lint.
      assert "$3" in MapSet.to_list(html_figures)
    end

    test "the pills link the index while fewer than two other pages exist", %{
      conn: conn,
      dir: dir
    } do
      # One page in the setup; a second makes the set two — the young
      # lane's rule: the pill renders, but it links the index, not a
      # page class that is not proven yet.
      write_page!(dir, "repocloud", "RepoCloud")
      Loader.load!(dir)

      html = html_response(get(conn, ~p"/compare/pikapods"), 200)

      assert html =~ "Also compare</h2>"
      assert html =~ "vs RepoCloud"
      assert html =~ ~s(<a href="/compare")
      refute html =~ ~s(href="/compare/repocloud")
    end

    test "the pills link the other pages once two exist", %{conn: conn, dir: dir} do
      write_page!(dir, "repocloud", "RepoCloud")
      write_page!(dir, "coolify", "Coolify")
      Loader.load!(dir)

      html = html_response(get(conn, ~p"/compare/pikapods"), 200)

      assert html =~ "Also compare</h2>"
      assert html =~ ~s(href="/compare/repocloud")
      assert html =~ ~s(href="/compare/coolify")
      assert html =~ "vs RepoCloud"
      assert html =~ "vs Coolify"
    end
  end

  describe "GET /compare/pikapods.md" do
    test "serves the page-shaped markdown as text/markdown", %{conn: conn} do
      conn = get(conn, ~p"/compare/pikapods.md")

      assert response(conn, 200)
      assert get_resp_header(conn, "content-type") == ["text/markdown; charset=utf-8"]

      markdown = conn.resp_body

      assert markdown =~ "# #{@fixture_title}"
      assert markdown =~ "> #{@fixture_description}"
      assert markdown =~ "Feature table last verified: December 2026"
      assert markdown =~ "- Pricing: https://www.example.com/"

      # The feature table as real markdown tables: the exact header,
      # the Yes/No cell mapping, and the string cells verbatim.
      assert markdown =~ "### The platform"
      assert markdown =~ "| Feature | FluxVale | PikaPods |"
      assert markdown =~ "| --- | --- | --- |"
      assert markdown =~ "| Catalog size | 10 | 132 |"
      assert markdown =~ "| Sleeps when idle | Yes | No |"
      assert markdown =~ "| Welcome credit | $3 | $5 |"

      # The prose body verbatim, FAQ section included (the whole page
      # as agents read it).
      assert markdown =~ "## Where they overlap"
      assert markdown =~ "Both run a curated catalog of open-source apps."
      assert markdown =~ "## Frequently asked questions"
      assert markdown =~ "### What are the alternatives to PikaPods?"
    end
  end

  describe "unknown slugs" do
    test "an unknown slug is a real 404 — crawlers get the truth", %{conn: conn} do
      # The endpoint rescues NoRouteError and renders the error view —
      # the crawler-visible fact is the 404 status itself.
      conn = get(conn, ~p"/compare/nope")

      assert conn.status == 404
    end

    test "an unknown slug with the .md suffix 404s like the HTML arm", %{conn: conn} do
      conn = get(conn, ~p"/compare/nope.md")

      assert conn.status == 404
    end
  end

  describe "the vehicle's machine-readable rows" do
    test "the sitemap lists the index and the page with its verified lastmod", %{conn: conn} do
      conn = get(conn, ~p"/sitemap.xml")
      xml = response(conn, 200)

      assert xml =~ "<loc>https://fluxvale.com/compare</loc>"

      assert xml =~
               "<loc>https://fluxvale.com/compare/pikapods</loc><lastmod>2026-12-04</lastmod>"
    end

    test "llms.txt carries the Comparisons section between Catalog and Docs, one .md line per page",
         %{
           conn: conn
         } do
      body = response(get(conn, ~p"/llms.txt"), 200)

      assert body =~ "## Comparisons"

      # The section sits between Catalog and Docs — the catalog slice
      # rides a seeded DB, so its presence branches on the body.
      if body =~ "## Catalog" do
        assert section_at(body, "## Catalog") < section_at(body, "## Comparisons")
      end

      assert section_at(body, "## Comparisons") < section_at(body, "## Docs")

      # The section's index line rides the controller's meta
      # description, then one .md line per page.
      assert body =~ "- [Compare](https://fluxvale.com/compare): #{@index_description}"

      assert body =~
               "- [#{@fixture_title}](https://fluxvale.com/compare/pikapods.md): #{@fixture_description}"
    end
  end

  defp section_at(body, heading) do
    body
    |> String.split(heading)
    |> hd()
    |> String.length()
  end

  # The page's rendered FAQ questions, scanned in document order —
  # the accordion rows are the template's only <summary> spans, so
  # this is exactly what a reader sees (the catalog test's idiom).
  defp visible_faq_questions(html) do
    ~r{<summary[^>]*>\s*<span[^>]*>(.*?)</span>}s
    |> Regex.scan(html)
    |> Enum.map(fn [_full, question] -> question end)
  end

  defp html_escape(text) do
    {:safe, iodata} = Phoenix.HTML.html_escape(text)
    IO.iodata_to_binary(iodata)
  end

  # Distinct $-figures ("$5", "$1.80") in a text — set-shaped, so the
  # subset assert reads: every figure the HTML carries, the page's
  # source carries too.
  defp price_set(text) do
    figures = Regex.scan(~r/\$\d[\d.,]*/, text)
    values = Enum.map(figures, &hd/1)
    MapSet.new(values)
  end
end
