defmodule FluxVale.Docs.FaqTest do
  @moduledoc false

  use ExUnit.Case, async: true

  alias FluxVale.Docs.Faq

  describe "parse/1" do
    test "extracts each ### heading as a question and its blocks as the answer" do
      body = """
      Some page prose first.

      ### How do I get an account?

      Write to [support](mailto:support@fluxvale.com). The name is `free`.

      ### Is there a free tier?

      Yes, **credits** *included*.
      """

      assert {:ok, items} = Faq.parse(body)

      assert [
               %{question: "How do I get an account?", answer_markdown: first},
               %{question: "Is there a free tier?", answer_markdown: second}
             ] = items

      assert first == "Write to [support](mailto:support@fluxvale.com). The name is `free`."
      assert second == "Yes, **credits** *included*."
    end

    test "content before the first question and after the answers belongs to no item" do
      body = """
      ## Frequently asked questions

      Intro prose.

      ### One question?

      The answer.

      ## Getting help

      - a list that is not an answer
      """

      assert {:ok, [%{question: "One question?", answer_markdown: "The answer."}]} =
               Faq.parse(body)
    end

    test "a heading-looking line inside a fenced block does not split the question" do
      body = """
      ### How do I configure it?

      Put this in the file:

      ```
      ### not a question
      ```

      That is all.
      """

      assert {:error, [error]} = Faq.parse(body)
      assert error =~ "a code block in the answer to \"How do I configure it?\""
    end

    test "a question heading must end in a question mark" do
      assert {:error, [error]} = Faq.parse("### How to top up\n\nWrite to support.\n")
      assert error == "question heading must end in a question mark (How to top up)"
    end

    test "a question without an answer is an empty answer" do
      assert {:error, [error]} = Faq.parse("### Is there an API?\n")
      assert error == "the answer to \"Is there an API?\" is empty"
    end

    test "disallowed blocks in answers fail with their name" do
      answers = %{
        "a list" => "- one\n- two\n",
        "a table" => "| a | b |\n| - | - |\n| 1 | 2 |\n",
        "a code block" => "```\ncode\n```\n",
        "raw HTML" => "<div>no</div>\n",
        "an image" => "![alt](/img.png)\n",
        "a heading" => "Some text\n===\n",
        "a thematic break" => "---\n",
        "a block quote" => "> quoted\n"
      }

      for {name, answer} <- answers do
        body = "### A question?\n\n#{answer}"

        assert {:error, [error]} = Faq.parse(body)
        assert error =~ name
        assert error =~ "the answer to \"A question?\""
      end
    end

    test "a nested heading while a question is open fails, before any question it does not" do
      nested = "### One?\n\nAnswer.\n\n#### Too deep\n\nTrailing prose.\n"

      assert {:error, [error]} = Faq.parse(nested)
      assert error == "nested heading in the answer to \"One?\""

      intro = "#### Deep intro heading\n\nProse.\n\n### One?\n\nAnswer.\n"

      assert {:ok, [%{question: "One?"}]} = Faq.parse(intro)
    end

    test "markup in a question heading yields the words the renderer shows" do
      body = "### How **big** is the `credit`?\n\nSmall.\n"

      assert {:ok, [%{question: "How big is the credit?"}]} = Faq.parse(body)
    end

    test "inline HTML and images in a question heading flatten to nothing" do
      # Both render no text content, so the flattening keeps the
      # question equal to its <h3>'s text, whitespace included.
      html = "### Does <b>it</b> work?\n\nYes.\n"

      assert {:ok, [%{question: "Does it work?"}]} = Faq.parse(html)

      imaged = "### Does the ![logo](/logo.png) render?\n\nYes.\n"

      assert {:ok, [%{question: "Does the  render?"}]} = Faq.parse(imaged)
    end

    test "soft and hard line breaks in an answer are valid paragraphs" do
      soft = "### One?\n\nLine one\nline two.\n"

      assert {:ok, [%{answer_markdown: "Line one\nline two."}]} = Faq.parse(soft)

      hard = "### One?\n\nKeep going\\\nstill talking.\n"

      assert {:ok, [%{answer_markdown: "Keep going\\\nstill talking."}]} = Faq.parse(hard)
    end

    test "a body with no question headings is ok with no items" do
      assert {:ok, []} = Faq.parse("## Just a section\n\nProse.\n")
    end
  end

  describe "answer_text/1" do
    test "reduces links to their text and drops emphasis and code markers" do
      answer =
        "Write to [support](mailto:support@fluxvale.com). The `fv` CLI is **fast** and *friendly*."

      assert Faq.answer_text(answer) ==
               "Write to support. The fv CLI is fast and friendly."
    end

    test "paragraphs join with a blank line, wrapped lines and breaks with newlines" do
      wrapped = "Line one\nline two.\n\nSecond paragraph."

      assert Faq.answer_text(wrapped) == "Line one\nline two.\n\nSecond paragraph."

      broken = "Keep going\\\nstill the same point."

      assert Faq.answer_text(broken) == "Keep going\nstill the same point."
    end

    test "autolinks reduce to their address text" do
      assert Faq.answer_text("See https://fluxvale.com/pricing for numbers.") ==
               "See https://fluxvale.com/pricing for numbers."
    end
  end
end
