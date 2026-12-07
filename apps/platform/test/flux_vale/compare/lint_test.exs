defmodule FluxVale.Compare.LintTest do
  @moduledoc false

  # async: true — the lint reads files and reports, it publishes
  # nothing. Fixture dirs are unique per test.

  use ExUnit.Case, async: true

  import TestSupport.CompareFixtures

  alias FluxVale.Compare.Lint

  setup context do
    dir = page_dir(context.test)
    {:ok, dir: dir}
  end

  defp broken(dir, name, find, replace, slug \\ "pikapods", right_name \\ "PikaPods") do
    source = page_source(slug, right_name)
    write_source!(dir, name <> ".md", break(source, find, replace))
    dir
  end

  describe "check/1 — a valid tree" do
    test "the valid page passes", %{dir: dir} do
      write_page!(dir, "pikapods")

      assert :ok = Lint.check(dir)
    end

    test "an optional H2 in its slot between Which one fits and the FAQ passes", %{dir: dir} do
      base = page_source("pikapods", "PikaPods")

      source =
        break(
          base,
          "## Frequently asked questions",
          "## Moving from PikaPods\n\nVolumes copy out.\n\n## Running your apps on FluxVale\n\nIt is plain.\n\n## Frequently asked questions"
        )

      write_source!(dir, "pikapods.md", source)

      assert :ok = Lint.check(dir)
    end

    test "the right side's slugified name threads through with a spaced name", %{dir: dir} do
      write_page!(dir, "repo-cloud", "Repo Cloud")

      assert :ok = Lint.check(dir)
    end

    test "a right name carrying punctuation passes, both heading sides normalizing alike", %{
      dir: dir
    } do
      write_page!(dir, "repo-cloud", "Repo-Cloud")

      assert :ok = Lint.check(dir)
    end
  end

  describe "check/1 — the FluxVale amount pin" do
    test "a drifted fluxvale amount fails, pinned to the welcome credit", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "fluxvale: \"$3\", pikapods: \"$5\"",
        "fluxvale: \"$4\", pikapods: \"$5\""
      )

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "only the welcome credit ($3)"
    end

    test "a mid-string dollar figure on the fluxvale side fails", %{dir: dir} do
      broken(dir, "pikapods", "fluxvale: \"Flat rate\"", "fluxvale: \"Flat rate, $0 setup\"")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "carries a dollar figure"
    end

    test "the typed welcome credit itself passes the pin", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "fluxvale: true, pikapods: \"$5\"",
        "fluxvale: \"$3\", pikapods: \"$5\""
      )

      assert :ok = Lint.check(dir)
    end
  end

  describe "check/1 — scanner edge cases" do
    test "a nonexistent content root fails instead of passing as empty" do
      absent = Path.join(System.tmp_dir!(), "compare-content-absent-992")
      refute File.exists?(absent)

      assert {:error, [error]} = Lint.check(absent)
      assert error =~ "does not exist"
    end

    test "overlapping title boundaries report a shape error instead of raising", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "PikaPods - Managed Open-Source App Hosting Compared - FluxVale",
        "- FluxVale"
      )

      assert {:error, errors} = Lint.check(dir)
      assert Enum.any?(errors, &(&1 =~ "title must be \"FluxVale vs <right name>"))
    end

    test "a slug carrying a URL delimiter is rejected", %{dir: dir} do
      broken(dir, "pikapods", "slug: pikapods", "slug: pika#pods")

      assert {:error, errors} = Lint.check(dir)
      assert Enum.any?(errors, &(&1 =~ "must be lowercase letters, digits and hyphens"))
    end

    test "a network-path further_reading href is rejected", %{dir: dir} do
      broken(dir, "pikapods", "href: /pricing", "href: //example.com/catalog")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "network-path reference"
    end

    test "an H2 inside a fenced code block is not a rendered heading", %{dir: dir} do
      source =
        break(
          page_source("pikapods", "PikaPods"),
          "## Where they overlap",
          "```\n## Where they overlap\n```\n\nReal prose."
        )

      write_source!(dir, "pikapods.md", source)

      assert {:error, errors} = Lint.check(dir)

      assert Enum.any?(
               errors,
               &(&1 =~ "missing required H2 heading \"Where they overlap\"")
             )
    end

    test "an indented fence marker does not hide a rendered heading", %{dir: dir} do
      base = page_source("pikapods", "PikaPods")
      indented = "    ```\n"
      insertion = indented <> "## Other PikaPods alternatives\n\nwords\n\n" <> indented

      source =
        break(base, "## Frequently asked questions", insertion <> "## Frequently asked questions")

      write_source!(dir, "pikapods.md", source)

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "H2 heading \"Other PikaPods alternatives\" is an alternatives section — a comparison page compares FluxVale with one competitor and names no other product"
    end

    test "a tilde-fenced block hides its heading-looking content", %{dir: dir} do
      base = page_source("pikapods", "PikaPods")
      insertion = "~~~\n## Other PikaPods alternatives\n~~~\n\n"

      source =
        break(base, "## Frequently asked questions", insertion <> "## Frequently asked questions")

      write_source!(dir, "pikapods.md", source)

      assert :ok = Lint.check(dir)
    end

    test "a backticked info string does not open a fence in the scanner", %{dir: dir} do
      base = page_source("pikapods", "PikaPods")
      wrapper = "``` `x`\n"
      insertion = wrapper <> "## Other PikaPods alternatives\n\nOther options.\n\n" <> wrapper

      source =
        break(base, "## Frequently asked questions", insertion <> "## Frequently asked questions")

      write_source!(dir, "pikapods.md", source)

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "H2 heading \"Other PikaPods alternatives\" is an alternatives section — a comparison page compares FluxVale with one competitor and names no other product"
    end

    test "a fence with a plain info string still hides its content", %{dir: dir} do
      base = page_source("pikapods", "PikaPods")
      insertion = "```ruby\n## Other PikaPods alternatives\n```\n\n"

      source =
        break(base, "## Frequently asked questions", insertion <> "## Frequently asked questions")

      write_source!(dir, "pikapods.md", source)

      assert :ok = Lint.check(dir)
    end

    test "a tilde-info opener does not blind the scanner mid-document", %{dir: dir} do
      base = page_source("pikapods", "PikaPods")

      insertion =
        "~~~ruby\n\n~~~\n\n## Other PikaPods alternatives\n\nElestio manages many tools.\n\n~~~\n\n"

      source =
        break(base, "## Frequently asked questions", insertion <> "## Frequently asked questions")

      write_source!(dir, "pikapods.md", source)

      assert {:error, errors} = Lint.check(dir)

      assert Enum.any?(
               errors,
               &(&1 =~
                   "H2 heading \"Other PikaPods alternatives\" is an alternatives section — a comparison page compares FluxVale with one competitor and names no other product")
             )
    end

    test "a tilde fence with an info string hides its content", %{dir: dir} do
      base = page_source("pikapods", "PikaPods")
      insertion = "~~~ruby\n## Other PikaPods alternatives\n~~~\n\n"

      source =
        break(base, "## Frequently asked questions", insertion <> "## Frequently asked questions")

      write_source!(dir, "pikapods.md", source)

      assert :ok = Lint.check(dir)
    end

    test "a tilde-info content line inside a fence does not hide a rendered alternatives heading",
         %{dir: dir} do
      base = page_source("pikapods", "PikaPods")

      insertion =
        "~~~\n\n~~~ ruby\n\n~~~\n\n## Other PikaPods alternatives\n\nElestio manages many tools.\n\n~~~ ruby\n\n"

      source =
        break(base, "## Frequently asked questions", insertion <> "## Frequently asked questions")

      write_source!(dir, "pikapods.md", source)

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "H2 heading \"Other PikaPods alternatives\" is an alternatives section — a comparison page compares FluxVale with one competitor and names no other product"
    end

    test "a content line shorter than its fence does not hide a rendered alternatives heading",
         %{dir: dir} do
      base = page_source("pikapods", "PikaPods")

      insertion =
        "~~~~~~\n\n~~~\n\n~~~~~~\n\n## Other PikaPods alternatives\n\nElestio manages many tools.\n\n~~~~~~\n\n"

      source =
        break(base, "## Frequently asked questions", insertion <> "## Frequently asked questions")

      write_source!(dir, "pikapods.md", source)

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "H2 heading \"Other PikaPods alternatives\" is an alternatives section — a comparison page compares FluxVale with one competitor and names no other product"
    end

    test "a tilde line inside a backtick fence does not hide a rendered alternatives heading",
         %{dir: dir} do
      base = page_source("pikapods", "PikaPods")

      insertion =
        "```\n\n~~~\n\n```\n\n## Other PikaPods alternatives\n\nElestio manages many tools.\n\n~~~\n\n"

      source =
        break(base, "## Frequently asked questions", insertion <> "## Frequently asked questions")

      write_source!(dir, "pikapods.md", source)

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "H2 heading \"Other PikaPods alternatives\" is an alternatives section — a comparison page compares FluxVale with one competitor and names no other product"
    end

    test "a fenced FAQ heading does not split the page", %{dir: dir} do
      source =
        break(
          page_source("pikapods", "PikaPods"),
          "## Frequently asked questions",
          "```\n## Frequently asked questions\n```"
        )

      write_source!(dir, "pikapods.md", source)

      assert {:error, errors} = Lint.check(dir)

      assert Enum.any?(
               errors,
               &(&1 =~ "missing required H2 heading \"Frequently asked questions\"")
             )
    end
  end

  describe "check/1 — frontmatter fields" do
    test "a missing required field is named", %{dir: dir} do
      broken(dir, "pikapods", "verified: 2026-12-04\n", "")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ ~s(missing required field "verified")
    end

    test "unknown fields are rejected with the allowed list", %{dir: dir} do
      broken(dir, "pikapods", "slug: pikapods\n", "slug: pikapods\napp: kavita\n")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "unknown field(s) app"

      assert error =~
               "allowed: title, description, slug, pair, verified, sources, feature_table, further_reading"
    end

    test "a non-string title is rejected", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        ~s(title: "FluxVale vs PikaPods - Managed Open-Source App Hosting Compared - FluxVale"),
        "title: 42"
      )

      assert {:error, errors} = Lint.check(dir)
      assert Enum.any?(errors, &(&1 =~ ~s("title" must be a string)))
    end
  end

  describe "check/1 — the title shape" do
    test "a period after vs fails the prefix rule", %{dir: dir} do
      broken(dir, "pikapods", "FluxVale vs PikaPods - ", "FluxVale vs. PikaPods - ")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ ~s[title must open with "FluxVale vs <right name>" (vs with no period)]
    end

    test "a title not ending in the brand fails the suffix rule", %{dir: dir} do
      broken(dir, "pikapods", "Compared - FluxVale\"", "Compared\"")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ ~s(title must end with " - FluxVale")
    end

    test "a descriptor under 20 characters fails", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        " - Managed Open-Source App Hosting Compared - FluxVale",
        " - Compared - FluxVale"
      )

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "title descriptor must be 20 to 60 characters (8)"
    end

    test "a title naming another right side fails", %{dir: dir} do
      broken(dir, "pikapods", "FluxVale vs PikaPods - ", "FluxVale vs RepoCloud - ")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ ~s(title must name the right side "PikaPods" exactly)
    end
  end

  describe "check/1 — the slug rules" do
    test "a slug that is not the filename stem is rejected", %{dir: dir} do
      write_page!(dir, "pikapods", "PikaPods", "other")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ ~s["slug" (pikapods) must equal the filename stem (other)]
    end

    test "a slug that is not the slugified right name is rejected", %{dir: dir} do
      write_page!(dir, "pikapods", "Repo Cloud")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ ~s["slug" (pikapods) must equal the pair.right name slugified (repo-cloud)]
    end
  end

  describe "check/1 — the pair" do
    test "a left side that is not FluxVale is rejected", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        ~s(left: {name: FluxVale, url: "https://fluxvale.com"}),
        ~s(left: {name: Other, url: "https://example.com"})
      )

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "pair.left must be exactly name FluxVale and url https://fluxvale.com"
    end

    test "a right side without a url is rejected", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        ~s(right: {name: PikaPods, url: "https://www.example.com/"}),
        "right: {name: PikaPods}"
      )

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "pair.right must carry a name and an http(s) url"
    end

    test "a non-http right url is rejected", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        ~s(right: {name: PikaPods, url: "https://www.example.com/"}),
        ~s(right: {name: PikaPods, url: "ftp://example.com"})
      )

      assert {:error, errors} = Lint.check(dir)
      assert Enum.any?(errors, &(&1 =~ "pair.right.url must be an http(s) url"))
    end
  end

  describe "check/1 — verified" do
    test "a malformed date is rejected", %{dir: dir} do
      broken(dir, "pikapods", "verified: 2026-12-04", "verified: soon")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ ~s("verified" must be a YYYY-MM-DD date)
    end

    test "a date in the future is rejected", %{dir: dir} do
      broken(dir, "pikapods", "verified: 2026-12-04", "verified: 2999-12-31")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ ~s["verified" must not be in the future (2999-12-31)]
    end
  end

  describe "check/1 — description" do
    test "a description over 155 characters is rejected", %{dir: dir} do
      long = "alternatives " <> String.duplicate("word ", 40)

      broken(
        dir,
        "pikapods",
        "PikaPods alternatives, compared with FluxVale: catalog breadth, price, regions, agents, and which one fits.",
        long
      )

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "description must be 155 characters or fewer (213)"
    end

    test "a description without the alternatives wording is rejected", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "PikaPods alternatives, compared with FluxVale: catalog breadth, price, regions, agents, and which one fits.",
        "PikaPods, compared with FluxVale: catalog breadth, price, regions, and which one fits."
      )

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ ~s[description must carry the alternatives wording (contain "alternatives")]
    end
  end

  describe "check/1 — sources" do
    test "an empty sources list is rejected", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "sources:\n  - {label: Pricing, url: \"https://www.example.com/\"}\n",
        "sources: []\n"
      )

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ ~s("sources" must be a non-empty list)
    end

    test "a source with a non-http url is rejected", %{dir: dir} do
      broken(dir, "pikapods", ~s(url: "https://www.example.com/"}), ~s(url: "example.com"}))

      assert {:error, errors} = Lint.check(dir)
      assert Enum.any?(errors, &(&1 =~ "source url must be an http(s) url"))
    end
  end

  describe "check/1 — feature_table" do
    test "one group fails the two-group floor", %{dir: dir} do
      base = page_source("pikapods", "PikaPods")
      no_pricing = break(base, "    - name: Pricing\n", "")

      no_billing_row =
        break(
          no_pricing,
          ~s[        - {feature: "Billing model", fluxvale: "Flat rate", pikapods: "Resource-based"}\n],
          ""
        )

      no_idle_row =
        break(
          no_billing_row,
          ~s[        - {feature: "Idle billing", fluxvale: "Storage only", pikapods: "Storage bills"}\n],
          ""
        )

      source =
        break(
          no_idle_row,
          ~s[        - {feature: "Welcome credit", fluxvale: "$3", pikapods: "$5"}\n],
          ""
        )

      write_source!(dir, "pikapods.md", source)

      assert {:error, errors} = Lint.check(dir)
      assert Enum.any?(errors, &(&1 =~ "feature_table groups must be 2 to 6 (1)"))
    end

    test "a group with fewer than three rows fails", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        ~s[        - {feature: "Welcome credit", fluxvale: "$3", pikapods: "$5"}\n],
        ""
      )

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "feature_table group rows must be 3 to 12 (2)"
    end

    test "a group without a name fails", %{dir: dir} do
      broken(dir, "pikapods", "    - name: Pricing\n", "    - weight: heavy\n")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "each feature_table group must carry a name and a rows list"
    end

    test "a row missing the competitor cell fails", %{dir: dir} do
      broken(dir, "pikapods", ", pikapods: \"132\"}", "}")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "feature_table row is missing a cell under \"pikapods\""
    end

    test "a third column key fails", %{dir: dir} do
      broken(dir, "pikapods", "pikapods: \"132\"}", "pikapods: \"132\", extra: \"x\"}")

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "unexpected feature_table column \"extra\" — columns are fluxvale and pikapods"
    end

    test "a string cell over 60 characters fails", %{dir: dir} do
      long = String.duplicate("x", 61)
      broken(dir, "pikapods", "pikapods: \"132\"", "pikapods: \"#{long}\"")

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "the \"pikapods\" cell must be a boolean or a string of at most 60 characters"
    end

    test "a non-boolean, non-string cell fails", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "fluxvale: true, pikapods: false",
        "fluxvale: [true], pikapods: false"
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "the \"fluxvale\" cell must be a boolean or a string of at most 60 characters"
    end
  end

  describe "check/1 — further_reading" do
    test "one entry fails the exactly-two rule", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "  - {title: App catalog, description: \"Ten open-source apps.\", href: /catalog}\n",
        ""
      )

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "further_reading must carry exactly two entries (1)"
    end

    test "a href without the leading slash fails", %{dir: dir} do
      broken(dir, "pikapods", "href: /catalog", "href: catalog")

      assert {:error, errors} = Lint.check(dir)

      assert Enum.any?(
               errors,
               &(&1 =~ "further_reading href must be an internal path starting with /")
             )
    end

    test "an external url behind a leading slash fails", %{dir: dir} do
      broken(dir, "pikapods", "href: /catalog", "href: /redirect?to=https://example.com")

      assert {:error, errors} = Lint.check(dir)
      assert Enum.any?(errors, &(&1 =~ "further_reading href must be internal, not a url"))
    end
  end

  describe "check/1 — copy rules" do
    test "an em dash in a frontmatter string fails", %{dir: dir} do
      broken(dir, "pikapods", " - FluxVale\"", " \u2014 FluxVale\"")

      assert {:error, errors} = Lint.check(dir)
      assert Enum.any?(errors, &(&1 =~ "title: em dashes are not allowed in page copy"))
    end

    test "a semicolon in a frontmatter string fails", %{dir: dir} do
      broken(dir, "pikapods", "pikapods: \"$5\"", "pikapods: \"$5; up\"")

      assert {:error, errors} = Lint.check(dir)

      assert Enum.any?(
               errors,
               &(&1 =~
                   "feature_table.groups[1].rows[2].pikapods: semicolons are not allowed in page copy")
             )
    end

    test "an em dash in body text fails", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "Both run a curated catalog",
        "Both run a curated catalog \u2014 managed"
      )

      assert {:error, errors} = Lint.check(dir)
      assert Enum.any?(errors, &(&1 =~ "body text: em dashes are not allowed in page copy"))
    end

    test "a semicolon in body text fails", %{dir: dir} do
      broken(dir, "pikapods", "Both run a curated catalog", "Both run one; a curated catalog")

      assert {:error, errors} = Lint.check(dir)
      assert Enum.any?(errors, &(&1 =~ "body text: semicolons are not allowed in page copy"))
    end

    test "a semicolon inside a code span is allowed", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "Both run a curated catalog",
        "Set `a;b` first. Both run a curated catalog"
      )

      assert :ok = Lint.check(dir)
    end
  end

  describe "check/1 — the one-competitor domain rules" do
    test "a body link to a third product fails", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "Both run a curated catalog of open-source apps.",
        "Both run a curated catalog of open-source apps. [Elestio](https://elest.io/) manages tools."
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "the link to https://elest.io/ must be on fluxvale.com or example.com — a comparison page compares FluxVale with one competitor and links no other product"
    end

    test "a FAQ answer link to a third product fails", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "FluxVale is the alternative compared on this page.",
        "FluxVale is the alternative compared on this page. [Elestio](https://elest.io/) manages tools."
      )

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "the link to https://elest.io/ must be on fluxvale.com or example.com"
    end

    test "a protocol-relative body link to a third product fails", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "Both run a curated catalog of open-source apps.",
        "Both run a curated catalog of open-source apps. [Elestio](//elest.io/) manages tools."
      )

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "the link to //elest.io/ must be on fluxvale.com or example.com"
    end

    test "a sources entry to a third product fails", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        ~s(- {label: Pricing, url: "https://www.example.com/"}),
        ~s(- {label: Elestio, url: "https://elest.io/"})
      )

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "the source url https://elest.io/ must be on fluxvale.com or example.com"
    end

    test "a source on the competitor's subdomain passes", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        ~s(- {label: Pricing, url: "https://www.example.com/"}),
        ~s(- {label: Help, url: "https://help.example.com/faq"})
      )

      assert :ok = Lint.check(dir)
    end

    test "a mailto or relative link passes the domain rule", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "Both run a curated catalog of open-source apps.",
        "Both run a curated catalog. [Mail](mailto:hi@example.com), [Pricing](/pricing) and [Site](https://example.com/) pass."
      )

      assert :ok = Lint.check(dir)
    end

    test "an uppercase host link to the competitor passes", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "Both run a curated catalog of open-source apps.",
        "Both run a curated catalog of open-source apps. [Site](https://EXAMPLE.com/) and [Help](https://HELP.example.com/faq) pass."
      )

      assert :ok = Lint.check(dir)
    end

    test "an uppercase host link to a third product fails", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "Both run a curated catalog of open-source apps.",
        "Both run a curated catalog of open-source apps. [Elestio](https://ELEST.io/) manages tools."
      )

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "the link to https://ELEST.io/ must be on fluxvale.com or example.com"
    end

    test "a slashed-scheme link to a third product fails", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "Both run a curated catalog of open-source apps.",
        "Both run a curated catalog of open-source apps. [Elestio](https:///elest.io/) manages tools."
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "the link to https:///elest.io/ must be on fluxvale.com or example.com"
    end

    test "a four-slash slashed-scheme link to a third product fails", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "Both run a curated catalog of open-source apps.",
        "Both run a curated catalog of open-source apps. [Elestio](https:////elest.io/) manages tools."
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "the link to https:////elest.io/ must be on fluxvale.com or example.com"
    end

    test "a slashed-scheme link to the competitor passes", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "Both run a curated catalog of open-source apps.",
        "Both run a curated catalog of open-source apps. [Their site](https:///www.example.com/) works."
      )

      assert :ok = Lint.check(dir)
    end

    test "an uppercase slashed-scheme link to a third product fails", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "Both run a curated catalog of open-source apps.",
        "Both run a curated catalog of open-source apps. [Elestio](HTTPS:///elest.io/) manages tools."
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "the link to HTTPS:///elest.io/ must be on fluxvale.com or example.com"
    end

    test "an uppercase slashed-scheme link to the competitor passes", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "Both run a curated catalog of open-source apps.",
        "Both run a curated catalog of open-source apps. [Their site](HTTPS:///www.example.com/) works."
      )

      assert :ok = Lint.check(dir)
    end

    test "an image of a third product fails the domain rule", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "Both run a curated catalog of open-source apps.",
        "Both run a curated catalog of open-source apps.\n\n![Elestio](https://elest.io/logo.png)\n"
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "the link to https://elest.io/logo.png must be on fluxvale.com or example.com"
    end

    test "an image on the competitor's own host passes", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "Both run a curated catalog of open-source apps.",
        "Both run a curated catalog of open-source apps.\n\n![Their logo](https://www.example.com/logo.png)\n"
      )

      assert :ok = Lint.check(dir)
    end

    test "a hostless pair url keeps the domain rules quiet", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        ~s(right: {name: PikaPods, url: "https://www.example.com/"}),
        ~s(right: {name: PikaPods, url: "example.com"})
      )

      assert {:error, errors} = Lint.check(dir)
      assert Enum.any?(errors, &(&1 =~ "pair.right.url must be an http(s) url"))
      refute Enum.any?(errors, &(&1 =~ "must be on fluxvale.com"))
    end

    test "a single-label host is its own registrable domain", %{dir: dir} do
      base = page_source("pikapods", "PikaPods")

      with_pair =
        break(
          base,
          ~s(right: {name: PikaPods, url: "https://www.example.com/"}),
          ~s(right: {name: PikaPods, url: "http://localhost/"})
        )

      with_source =
        break(
          with_pair,
          ~s(- {label: Pricing, url: "https://www.example.com/"}),
          ~s(- {label: Pricing, url: "http://localhost/pricing"})
        )

      source =
        break(
          with_source,
          "Both run a curated catalog of open-source apps.",
          "Both run a curated catalog of open-source apps. [Local](http://localhost/docs) too."
        )

      write_source!(dir, "pikapods.md", source)

      assert :ok = Lint.check(dir)
    end

    test "a pair on a multi-label suffix fails closed", %{dir: dir} do
      base = page_source("pikapods", "PikaPods")

      with_pair =
        break(
          base,
          ~s(right: {name: PikaPods, url: "https://www.example.com/"}),
          ~s(right: {name: PikaPods, url: "https://www.example.co.uk/"})
        )

      source =
        break(
          with_pair,
          "Both run a curated catalog of open-source apps.",
          "Both run a curated catalog of open-source apps. [Other](https://other.co.uk/) manages tools."
        )

      write_source!(dir, "pikapods.md", source)

      assert {:error, errors} = Lint.check(dir)

      assert Enum.any?(
               errors,
               &(&1 =~
                   "the link to https://other.co.uk/ must be on fluxvale.com or example.co.uk")
             )

      assert Enum.any?(
               errors,
               &(&1 =~
                   "the source url https://www.example.com/ must be on fluxvale.com or example.co.uk")
             )
    end
  end

  describe "check/1 — body grammar" do
    test "a missing required H2 is named", %{dir: dir} do
      broken(dir, "pikapods", "## Which one fits\n", "")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "missing required H2 heading \"Which one fits\""
    end

    test "required H2s out of order fail", %{dir: dir} do
      overlap = "## Where they overlap\n\nBoth run a curated catalog of open-source apps.\n\n"

      differs =
        "## Where FluxVale differs\n\n**Sleep.** An idle app sleeps after an hour and wakes on the next visit.\n\n"

      base = page_source("pikapods", "PikaPods")
      source = break(base, overlap <> differs, differs <> overlap)

      write_source!(dir, "pikapods.md", source)

      assert {:error, errors} = Lint.check(dir)
      assert Enum.any?(errors, &(&1 =~ "required H2 headings are out of order"))
    end

    test "a duplicated required H2 fails", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "## Where they overlap",
        "## Where they overlap\n\nAgain.\n\n## Where they overlap"
      )

      assert {:error, errors} = Lint.check(dir)

      assert Enum.any?(
               errors,
               &(&1 =~ "H2 heading \"Where they overlap\" appears more than once")
             )
    end

    test "an unexpected H2 fails", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "## Frequently asked questions",
        "## Surprise section\n\nWords.\n\n## Frequently asked questions"
      )

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "unexpected H2 heading \"Surprise section\""
    end

    test "an unexpected H2 in a fence-parity desync window fails the membership rule", %{
      dir: dir
    } do
      base = page_source("pikapods", "PikaPods")

      # The raw line scan reads the six-tilde fence, closes it at the
      # shorter run, and re-opens — the heading between sits in a
      # scanner fence. The parser closes only at the matching length,
      # so the heading between renders and the membership rule, riding
      # the parsed headings, fails it.
      insertion =
        "~~~~~~\n\n~~~\n\n~~~~~~\n\n## Surprise section\n\nElestio manages many tools.\n\n~~~~~~\n\n"

      source =
        break(base, "## Frequently asked questions", insertion <> "## Frequently asked questions")

      write_source!(dir, "pikapods.md", source)

      assert {:error, [error]} = Lint.check(dir)

      assert error =~ "unexpected H2 heading \"Surprise section\""

      refute error =~ "alternatives section"
    end

    test "an alternatives H2 fails with its own message, not a generic unexpected H2", %{
      dir: dir
    } do
      broken(
        dir,
        "pikapods",
        "## Frequently asked questions",
        "## Other PikaPods alternatives\n\nElestio manages many tools.\n\n## Frequently asked questions"
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "H2 heading \"Other PikaPods alternatives\" is an alternatives section — a comparison page compares FluxVale with one competitor and names no other product"

      refute error =~ "unexpected H2 heading"
    end

    test "an alternatives heading with an inline code span fails via the mirror", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "## Frequently asked questions",
        "## The `PikaPods` alternatives\n\nwords\n\n## Frequently asked questions"
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "H2 heading \"The PikaPods alternatives\" is an alternatives section — a comparison page compares FluxVale with one competitor and names no other product"
    end

    test "a bold-wrapped alternatives heading fails via the mirror", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "## Frequently asked questions",
        "## **Other PikaPods** alternatives\n\nwords\n\n## Frequently asked questions"
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "H2 heading \"Other PikaPods alternatives\" is an alternatives section — a comparison page compares FluxVale with one competitor and names no other product"
    end

    test "an invisible trailing character on a desynced alternatives heading fails the lint", %{
      dir: dir
    } do
      base = page_source("pikapods", "PikaPods")

      insertion =
        "~~~ruby\n\n~~~\n\n## Other PikaPods alternatives\u200B\n\nElestio manages many tools.\n\n~~~\n\n"

      source =
        break(base, "## Frequently asked questions", insertion <> "## Frequently asked questions")

      write_source!(dir, "pikapods.md", source)

      assert {:error, errors} = Lint.check(dir)

      assert Enum.any?(
               errors,
               &(&1 =~
                   "H2 heading \"Other PikaPods alternatives\" is an alternatives section — a comparison page compares FluxVale with one competitor and names no other product")
             )
    end

    test "an invisible trailing character on an alternatives heading fails via the mirror", %{
      dir: dir
    } do
      broken(
        dir,
        "pikapods",
        "## Frequently asked questions",
        "## Other PikaPods alternatives\u200B\n\nwords\n\n## Frequently asked questions"
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "H2 heading \"Other PikaPods alternatives\" is an alternatives section — a comparison page compares FluxVale with one competitor and names no other product"
    end

    test "a byte-order mark on an alternatives heading fails via the mirror", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "## Frequently asked questions",
        "## Other PikaPods alternatives\uFEFF\n\nwords\n\n## Frequently asked questions"
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "H2 heading \"Other PikaPods alternatives\" is an alternatives section — a comparison page compares FluxVale with one competitor and names no other product"
    end

    test "an alternatives heading ending in a variation selector fails via the mirror", %{
      dir: dir
    } do
      broken(
        dir,
        "pikapods",
        "## Frequently asked questions",
        "## Other PikaPods alternatives\uFE0F\n\nwords\n\n## Frequently asked questions"
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "H2 heading \"Other PikaPods alternatives\" is an alternatives section — a comparison page compares FluxVale with one competitor and names no other product"

      refute error =~ "unexpected H2 heading"
    end

    test "an alternatives heading ending in a braille blank fails via the mirror", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "## Frequently asked questions",
        "## Other PikaPods alternatives\u2800\n\nwords\n\n## Frequently asked questions"
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "H2 heading \"Other PikaPods alternatives\" is an alternatives section — a comparison page compares FluxVale with one competitor and names no other product"

      refute error =~ "unexpected H2 heading"
    end

    test "a space sheltered by a zero-width space on a desynced alternatives heading fails the lint",
         %{dir: dir} do
      base = page_source("pikapods", "PikaPods")

      insertion =
        "~~~ruby\n\n~~~\n\n## Other PikaPods alternatives \u200B\n\nElestio manages many tools.\n\n~~~\n\n"

      source =
        break(base, "## Frequently asked questions", insertion <> "## Frequently asked questions")

      write_source!(dir, "pikapods.md", source)

      assert {:error, errors} = Lint.check(dir)

      assert Enum.any?(
               errors,
               &(&1 =~
                   "H2 heading \"Other PikaPods alternatives\" is an alternatives section — a comparison page compares FluxVale with one competitor and names no other product")
             )
    end

    test "a space sheltered by a byte-order mark fails via the mirror", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "## Frequently asked questions",
        "## Other PikaPods alternatives \uFEFF\n\nwords\n\n## Frequently asked questions"
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "H2 heading \"Other PikaPods alternatives\" is an alternatives section — a comparison page compares FluxVale with one competitor and names no other product"
    end

    test "a bold-wrapped alternatives heading with a sheltered trailing space fails via the mirror",
         %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "## Frequently asked questions",
        "## **Other PikaPods** alternatives \u200B\n\nwords\n\n## Frequently asked questions"
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "H2 heading \"Other PikaPods alternatives\" is an alternatives section — a comparison page compares FluxVale with one competitor and names no other product"
    end

    test "a setext alternatives heading fails the lint", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "## Frequently asked questions",
        "Other PikaPods alternatives\n---\n\nElestio manages many tools.\n\n## Frequently asked questions"
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "H2 heading \"Other PikaPods alternatives\" is an alternatives section — a comparison page compares FluxVale with one competitor and names no other product"
    end

    test "a setext h1 fails the same guard", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "## Where they overlap",
        "Where they overlap\n===\n\nBoth run a curated catalog of open-source apps."
      )

      assert {:error, errors} = Lint.check(dir)

      assert Enum.any?(
               errors,
               &(&1 =~
                   "heading at line 2 is not a plain \"## \" ATX heading — comparison pages carry ## sections")
             )
    end

    test "an ATX h1 alternatives heading fails the guard", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "## Frequently asked questions",
        "# Other PikaPods alternatives\n\nElestio manages many tools.\n\n## Frequently asked questions"
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "heading at line 20 is not a plain \"## \" ATX heading — comparison pages carry ## sections"

      refute error =~ "unexpected H2 heading"
    end

    test "an ATX h4 in prose fails the guard", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "## Frequently asked questions",
        "#### Other PikaPods alternatives\n\nElestio manages many tools.\n\n## Frequently asked questions"
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "heading at line 20 is not a plain \"## \" ATX heading — comparison pages carry ## sections"

      refute error =~ "unexpected H2 heading"
    end

    test "a setext heading in the FAQ gap fails the guard", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "## Frequently asked questions",
        "## Frequently asked questions\n\nGap section\n---"
      )

      assert {:error, [membership, guard]} = Lint.check(dir)
      assert membership =~ "unexpected H2 heading \"Gap section\""

      assert guard =~
               "heading at line 22 is not a \"### \" question — the FAQ carries ### questions only"
    end

    test "an ATX h2 in the FAQ gap fails the guard", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "## Frequently asked questions",
        "## Frequently asked questions\n\n## Gap section"
      )

      assert {:error, errors} = Lint.check(dir)

      assert Enum.any?(
               errors,
               &(&1 =~
                   "heading at line 22 is not a \"### \" question — the FAQ carries ### questions only")
             )
    end

    test "a blockquoted heading fails with the accurate message", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "## Frequently asked questions",
        "> ## Quoted heading\n\n## Frequently asked questions"
      )

      assert {:error, [membership, guard]} = Lint.check(dir)
      assert membership =~ "unexpected H2 heading \"Quoted heading\""

      assert guard =~
               "heading at line 20 is not a plain \"## \" ATX heading — comparison pages carry ## sections"
    end

    test "a hash-run text line with a setext underline fails the lint", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "## Frequently asked questions",
        "#Other PikaPods alternatives\n---\n\nElestio manages many tools.\n\n## Frequently asked questions"
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "H2 heading \"Other PikaPods alternatives\" is an alternatives section — a comparison page compares FluxVale with one competitor and names no other product"
    end

    test "a ##Text line with a setext underline fails the guard", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "## Frequently asked questions",
        "##Text\n---\n\nElestio manages many tools.\n\n## Frequently asked questions"
      )

      assert {:error, [membership, guard]} = Lint.check(dir)
      assert membership =~ "unexpected H2 heading \"##Text\""

      assert guard =~
               "heading at line 20 is not a plain \"## \" ATX heading — comparison pages carry ## sections"
    end

    test "a ####Text line with a setext underline fails the guard", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "## Frequently asked questions",
        "####Text\n---\n\nElestio manages many tools.\n\n## Frequently asked questions"
      )

      assert {:error, [membership, guard]} = Lint.check(dir)
      assert membership =~ "unexpected H2 heading \"####Text\""

      assert guard =~
               "heading at line 20 is not a plain \"## \" ATX heading — comparison pages carry ## sections"
    end

    test "an ATX heading with leading spaces stays governed and passes", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "## Where they overlap",
        " ## Where they overlap"
      )

      assert :ok = Lint.check(dir)
    end

    test "a thematic break is not a setext heading", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "Both run a curated catalog of open-source apps.",
        "Both run a curated catalog of open-source apps.\n\n---\n\nBroken only visually."
      )

      assert :ok = Lint.check(dir)
    end

    test "an optional H2 outside its slot fails", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "## Which one fits",
        "## Moving from PikaPods\n\nVolumes copy out.\n\n## Which one fits"
      )

      assert {:error, errors} = Lint.check(dir)

      assert Enum.any?(
               errors,
               &(&1 =~
                   "optional H2 heading \"Moving from PikaPods\" is only allowed between \"Which one fits\" and \"Frequently asked questions\"")
             )
    end

    test "an optional H2 with a stray character outside its slot fails the position check", %{
      dir: dir
    } do
      broken(
        dir,
        "pikapods",
        "## Which one fits",
        "## Moving from PikaPods!\n\nVolumes copy out.\n\n## Which one fits"
      )

      assert {:error, errors} = Lint.check(dir)

      assert Enum.any?(
               errors,
               &(&1 =~
                   "optional H2 heading \"Moving from PikaPods\" is only allowed between \"Which one fits\" and \"Frequently asked questions\"")
             )
    end

    test "an anchor with a stray character still finds the slot for the position check", %{
      dir: dir
    } do
      base = page_source("pikapods", "PikaPods")

      source =
        break(
          base,
          "## Which one fits",
          "## Moving from PikaPods\n\nVolumes copy out.\n\n## Which one fits!"
        )

      write_source!(dir, "pikapods.md", source)

      assert {:error, errors} = Lint.check(dir)

      # The punctuated anchor matches its slot through the normalized
      # lookup, so the position rule fires beside the required rule's
      # own missing-heading error.
      assert Enum.any?(
               errors,
               &(&1 =~
                   "optional H2 heading \"Moving from PikaPods\" is only allowed between \"Which one fits\" and \"Frequently asked questions\"")
             )

      assert Enum.any?(
               errors,
               &(&1 =~ "missing required H2 heading \"Which one fits\"")
             )
    end

    test "a stray-character duplicate of an anchor fails the page", %{dir: dir} do
      base = page_source("pikapods", "PikaPods")

      # The real anchor, a punctuated duplicate beside it, and an
      # optional before them both: the exact required scan sees one
      # anchor and stays quiet, so only the normalized lookup can
      # catch the duplicate - and it must fail the page rather than
      # disarm the position check.
      source =
        break(
          base,
          "## Which one fits",
          "## Moving from PikaPods\n\nVolumes copy out.\n\n## Which one fits!\n\nMore words.\n\n## Which one fits"
        )

      write_source!(dir, "pikapods.md", source)

      assert {:error, errors} = Lint.check(dir)

      assert Enum.any?(
               errors,
               &(&1 =~ "H2 heading \"Which one fits\" appears more than once")
             )
    end

    test "an optional H2 after the FAQ fails the same slot rule", %{dir: dir} do
      source =
        break(
          page_source("pikapods", "PikaPods"),
          "The data is yours on both services.",
          "The data is yours on both services.\n\n## Moving from PikaPods\n\nVolumes copy out."
        )

      write_source!(dir, "pikapods.md", source)

      assert {:error, errors} = Lint.check(dir)

      assert Enum.any?(
               errors,
               &(&1 =~
                   "optional H2 heading \"Moving from PikaPods\" is only allowed between \"Which one fits\" and \"Frequently asked questions\"")
             )
    end

    test "an H3 outside the FAQ fails", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "**Sleep.** An idle app sleeps",
        "### Deep dive\n\nWords.\n\n**Sleep.** An idle app sleeps"
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "H3 heading \"### Deep dive\" is only allowed under \"Frequently asked questions\""
    end

    test "an H3 question without a question mark fails", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "### Can I move my apps from PikaPods to FluxVale?",
        "### How to move"
      )

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "question heading must end in a question mark (How to move)"
    end

    test "two FAQ questions fail the count rule", %{dir: dir} do
      questions = [
        "### What happens to a paused pod on each service?",
        "### Can I move my apps from PikaPods to FluxVale?"
      ]

      source =
        Enum.reduce(questions, page_source("pikapods", "PikaPods"), fn question, acc ->
          break(acc, question, "")
        end)

      write_source!(dir, "pikapods.md", source)

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "a comparison page needs 3 to 6 FAQ questions (2)"
    end

    test "a list in an answer fails the answer grammar", %{dir: dir} do
      broken(dir, "pikapods", "No SSH is documented. SFTP covers files.", "- one\n- two")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "a list in the answer to"
    end

    test "an empty answer fails", %{dir: dir} do
      broken(dir, "pikapods", "No SSH is documented. SFTP covers files.", "")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "the answer to \"Does PikaPods have SSH access?\" is empty"
    end

    test "a wrong first FAQ question fails", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "### What are the alternatives to PikaPods?",
        "### What is PikaPods?"
      )

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "the first FAQ question must be \"What are the alternatives to PikaPods?\""
    end

    test "a markdown table in the body fails", %{dir: dir} do
      table = "| Feature | FluxVale |\n| ------- | -------- |\n| Sleep   | yes      |\n"

      broken(
        dir,
        "pikapods",
        "Both run a curated catalog of open-source apps.",
        "Both run a curated catalog.\n\n" <> table
      )

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "no markdown table is allowed in the body"
    end

    test "a duplicate anchor leaves the optional position rule quiet", %{dir: dir} do
      base = page_source("pikapods", "PikaPods")

      doubled =
        break(
          base,
          "## Which one fits",
          "## Which one fits\n\nAgain.\n\n## Moving from PikaPods\n\nVolumes copy out.\n\n## Which one fits"
        )

      write_source!(dir, "pikapods.md", doubled)

      assert {:error, errors} = Lint.check(dir)
      assert Enum.any?(errors, &(&1 =~ "H2 heading \"Which one fits\" appears more than once"))
    end

    test "a fenced code block's semicolons are outside the copy rule", %{dir: dir} do
      block = "Check disk use:\n\n```\ndf -h; du -sh\n```\n"

      broken(
        dir,
        "pikapods",
        "Both run a curated catalog of open-source apps.",
        "Both run a curated catalog.\n\n" <> block
      )

      assert :ok = Lint.check(dir)
    end

    test "a soft break inside a paragraph passes the copy walk", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "Both run a curated catalog of open-source apps.",
        "Both run a curated catalog\nof open-source apps."
      )

      assert :ok = Lint.check(dir)
    end
  end

  describe "check/1 — parsing" do
    test "invalid YAML is reported", %{dir: dir} do
      write_source!(dir, "bad-yaml.md", "---\ntitle: [unclosed\n---\n\nBody\n")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "invalid YAML"
    end

    test "missing frontmatter is reported", %{dir: dir} do
      write_source!(dir, "no-front.md", "Just a body, no frontmatter.\n")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "missing frontmatter"
    end

    test "every error names its file", %{dir: dir} do
      broken(dir, "broken", "verified: 2026-12-04\n", "")

      assert {:error, errors} = Lint.check(dir)
      assert Enum.all?(errors, &String.starts_with?(&1, "broken.md:"))
    end
  end

  describe "check/1 — non-string values and malformed shapes" do
    test "a pair.right without a name keeps the derived rules quiet", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        ~s[right: {name: PikaPods, url: "https://www.example.com/"}],
        ~s[right: {url: "https://www.example.com/"}]
      )

      assert {:error, errors} = Lint.check(dir)
      assert Enum.any?(errors, &(&1 =~ "pair.right must carry a name and an http(s) url"))
      refute Enum.any?(errors, &(&1 =~ "must be a YYYY-MM-DD date"))
    end

    test "non-string source label and url are rejected", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        ~s[- {label: Pricing, url: "https://www.example.com/"}],
        "- {label: 42, url: 43}"
      )

      assert {:error, errors} = Lint.check(dir)
      assert Enum.any?(errors, &(&1 =~ "source label must be a non-empty string"))
      assert Enum.any?(errors, &(&1 =~ "source url must be an http(s) url (43)"))
    end

    test "a descriptor containing a hyphen separator fails the title shape", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        " - Managed Open-Source App Hosting Compared - FluxVale",
        " - Managed - App Hosting Compared - FluxVale"
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "title must be \"FluxVale vs <right name> - <descriptor> - FluxVale\" with plain hyphens"
    end

    test "a blank right-side name is rejected", %{dir: dir} do
      broken(dir, "pikapods", "right: {name: PikaPods,", "right: {name: \"\",")

      assert {:error, errors} = Lint.check(dir)
      assert Enum.any?(errors, &(&1 =~ "pair.right.name must be a non-empty string"))
    end

    test "a sources entry that is not a label-url pair is rejected", %{dir: dir} do
      broken(dir, "pikapods", ~s[- {label: Pricing, url: "https://www.example.com/"}], "- flat")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "each source must carry a label and an http(s) url"
    end

    test "a non-string verified is rejected", %{dir: dir} do
      broken(dir, "pikapods", "verified: 2026-12-04", "verified: 42")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ ~s("verified" must be a YYYY-MM-DD date)
    end

    test "a feature_table row without a feature fails", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        ~s[- {feature: "Sleeps when idle", fluxvale: true, pikapods: false}],
        "- {fluxvale: true, pikapods: false}"
      )

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "each feature_table row must carry a feature"
    end

    test "a further_reading entry missing its description fails", %{dir: dir} do
      broken(
        dir,
        "pikapods",
        "  - {title: App catalog, description: \"Ten open-source apps.\", href: /catalog}",
        "  - {title: App catalog, href: /catalog}"
      )

      assert {:error, [error]} = Lint.check(dir)

      assert error =~
               "each further_reading entry must carry a title, a description and an internal href"
    end

    test "a non-string further_reading href fails", %{dir: dir} do
      broken(dir, "pikapods", "href: /catalog", "href: 42")

      assert {:error, [error]} = Lint.check(dir)
      assert error =~ "further_reading href must be an internal path (42)"
    end
  end

  describe "file_paths/1" do
    test "lists only markdown files, sorted", %{dir: dir} do
      write_page!(dir, "b-page")
      write_page!(dir, "a-page")
      write_source!(dir, "notes.txt", "not a page")

      first_path = Path.join(dir, "a-page.md")
      second_path = Path.join(dir, "b-page.md")
      assert Lint.file_paths(dir) == [first_path, second_path]
    end
  end

  describe "faq_split/1" do
    test "splits at the FAQ heading and drops the heading from both halves" do
      source = page_source("pikapods", "PikaPods")
      {:ok, _attrs, body} = FluxVale.Markdown.parse(source)

      {prose, faq} = Lint.faq_split(body)

      assert prose =~ "## Where they overlap"
      assert prose =~ "## Which one fits"
      refute prose =~ "## Other PikaPods alternatives"
      refute prose =~ "Frequently asked questions"

      assert faq =~ "### What are the alternatives to PikaPods?"
      refute faq =~ "## Frequently asked questions"
      refute faq =~ "## Other PikaPods alternatives"
    end

    test "a body without the FAQ heading splits to nil" do
      {prose, faq} = Lint.faq_split("Just prose.\n")

      assert prose == "Just prose.\n"
      assert faq == nil
    end

    test "a FAQ heading inside a fenced code block does not split" do
      body = "Prose.\n\n```\n## Frequently asked questions\n```\n\nMore prose.\n"

      {prose, faq} = Lint.faq_split(body)

      assert prose == body
      assert faq == nil
    end
  end
end
