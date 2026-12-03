defmodule FluxVale.Docs.Faq do
  @moduledoc """
  The docs FAQ convention (#962): a `faq: true` page carries each
  question as an `### ` heading ending in a question mark, its answer
  the markdown up to the next heading. FAQPage structured data
  compiles from that same shape, so the markup and what the page
  renders cannot drift.

  This module is the one parser of the shape: `parse/1` extracts the
  items and both consumers ride it — `FluxVale.Docs.Lint` holds every
  `faq: true` page to the grammar it reports, and
  `FluxVale.Docs.Loader` compiles the JSON-LD items from the same
  parse. `answer_text/1` reduces an answer to plain text (links to
  their text, emphasis and code markers gone), the JSON-LD `text`
  grammar, matching the catalog's FAQ items. An answer may hold
  paragraphs, links, inline code and emphasis only, because that is
  exactly what the reducer walks — anything else fails `parse/1`
  rather than silently dropping out of the answer.
  """

  alias FluxVale.Markdown

  @typedoc "One question and the raw markdown slice of its answer."
  @type item :: %{question: String.t(), answer_markdown: String.t()}

  # ATX headings, up to three spaces in, level one to six, a space
  # after the hashes or the end of the line (an empty heading).
  @heading_pattern ~r/^ {0,3}(\#{1,6})(\s|$)/

  # A fence opens on three or more backticks or tildes. Inside one, no
  # line is a heading: a fenced `### ` line must not split a question.
  @fence_pattern ~r/^ {0,3}(`{3,}|~{3,})/

  @doc """
  The FAQ items of a page body: `{:ok, items}`, `[]` when the body
  carries no `### ` question heading, or `{:error, reasons}` with one
  message per grammar failure. Each item's `answer_markdown` is the
  exact source slice the page renders, so `Markdown.render/1` of it is
  byte-identical to its slice of `page.html`.
  """
  @spec parse(String.t()) :: {:ok, [item()]} | {:error, [String.t()]}
  def parse(body) do
    %{items: items, errors: errors} =
      body
      |> String.split("\n")
      |> scan_lines(%{question: nil, items: [], errors: [], fence: nil})

    if errors == [], do: {:ok, Enum.reverse(items)}, else: {:error, Enum.reverse(errors)}
  end

  @doc """
  An answer's plain text, the JSON-LD `acceptedAnswer.text` value:
  links reduced to their text, emphasis and inline-code markers gone,
  paragraphs joined by a blank line. The clauses walk exactly the
  grammar the lint holds answers to.
  """
  @spec answer_text(String.t()) :: String.t()
  def answer_text(answer_markdown) do
    document = Markdown.document(answer_markdown)

    paragraphs = Enum.map(document.nodes, &paragraph_text/1)
    Enum.join(paragraphs, "\n\n")
  end

  # ---- Extraction ----

  # One line at a time: headings split sections, a fence hides
  # heading-looking lines from the split, and every other line inside
  # an open question accumulates as its answer. Lines outside any
  # question — the page's prose before, between, and after the
  # questions — belong to no item and are not constrained.
  defp scan_lines([], state), do: close_question(state)
  defp scan_lines([line | rest], state), do: scan_lines(rest, consume(line, state))

  # Inside a fence only the closing line matters; the fence's own
  # lines stay in the answer slice, so a disallowed or unterminated
  # fence fails the grammar check as a code block.
  defp consume(line, %{fence: fence} = state) when fence != nil do
    if closes_fence?(line, fence) do
      %{state | fence: nil, question: append_answer(state.question, line)}
    else
      %{state | question: append_answer(state.question, line)}
    end
  end

  defp consume(line, %{fence: nil} = state) do
    cond do
      heading = heading_of(line) ->
        open_heading(state, heading)

      fence = fence_of(line) ->
        %{state | fence: fence, question: append_answer(state.question, line)}

      true ->
        %{state | question: append_answer(state.question, line)}
    end
  end

  defp heading_of(line) do
    case Regex.run(@heading_pattern, line) do
      [_match, hashes, _space_or_eol] -> {String.length(hashes), line}
      nil -> nil
    end
  end

  defp fence_of(line) do
    case Regex.run(@fence_pattern, line) do
      [_match, marker] -> {String.first(marker), String.length(marker)}
      nil -> nil
    end
  end

  # A closing fence: the same character, at least as many of them, no
  # other content on the line (the CommonMark rule).
  defp closes_fence?(line, {char, length}) do
    trimmed = String.trim(line)

    String.starts_with?(trimmed, char) and
      String.trim(trimmed, char) == "" and
      String.length(trimmed) >= length
  end

  defp append_answer(nil, _line), do: nil

  defp append_answer(question, line),
    do: %{question | answer_lines: [line | question.answer_lines]}

  # A heading closes the open answer. Level three opens the next
  # question, validating the question mark; level one and two are page
  # structure the convention allows around the questions; deeper is a
  # nested heading and fails when it follows a question, because the
  # content it carries would sit outside every answer.
  defp open_heading(state, {level, line}) do
    nested_question = if level > 3 and state.question, do: state.question.text
    state = close_question(state)

    cond do
      level == 3 ->
        open_question(state, line)

      nested_question ->
        error = "nested heading in the answer to \"#{nested_question}\""
        %{state | errors: [error | state.errors]}

      true ->
        state
    end
  end

  defp open_question(state, line) do
    question = question_text(line)

    errors =
      if String.ends_with?(question, "?") do
        state.errors
      else
        ["question heading must end in a question mark (#{question})" | state.errors]
      end

    %{state | question: %{text: question, answer_lines: []}, errors: errors}
  end

  # The question text as the renderer flattens it: the heading line
  # parsed with the page's markdown, inline nodes reduced to text.
  # Markup in a question heading (`### **Bold** question?`) yields the
  # same words the rendered <h3> shows.
  defp question_text(line) do
    document = Markdown.document(line)

    # The line matched the ATX pattern, so comrak parses it as exactly
    # one heading.
    [%MDEx.Heading{nodes: nodes}] = document.nodes

    inline_text(nodes)
  end

  # The open question closes: its answer validated against the
  # grammar, the item kept. An empty answer is its own failure.
  defp close_question(%{question: nil} = state), do: state

  defp close_question(%{question: question, items: items, errors: errors} = state) do
    lines = Enum.reverse(question.answer_lines)
    trimmed = trim_blank_edges(lines)
    answer = Enum.join(trimmed, "\n")

    errors =
      if answer == "" do
        ["the answer to \"#{question.text}\" is empty" | errors]
      else
        grammar_errors(answer, question.text, errors)
      end

    item = %{question: question.text, answer_markdown: answer}

    %{state | question: nil, items: [item | items], errors: errors}
  end

  # Blank edges off the slice: the lines between one heading and the
  # next, without the leading and trailing blanks.
  defp trim_blank_edges(lines) do
    lines
    |> Enum.drop_while(&blank_line?/1)
    |> Enum.reverse()
    |> Enum.drop_while(&blank_line?/1)
    |> Enum.reverse()
  end

  defp blank_line?(line), do: String.trim(line) == ""

  # ---- Grammar ----

  defp grammar_errors(answer, question, errors) do
    document = Markdown.document(answer)
    block_errors(document.nodes, question, errors)
  end

  defp block_errors([], _question, errors), do: errors

  defp block_errors([%MDEx.Paragraph{nodes: nodes} | rest], question, errors) do
    block_errors(rest, question, inline_errors(nodes, question, errors))
  end

  defp block_errors([node | rest], question, errors) do
    block_errors(rest, question, [offender(node, question) | errors])
  end

  defp inline_errors([], _question, errors), do: errors

  defp inline_errors([%MDEx.Text{} | rest], question, errors),
    do: inline_errors(rest, question, errors)

  defp inline_errors([%MDEx.Code{} | rest], question, errors),
    do: inline_errors(rest, question, errors)

  defp inline_errors([%MDEx.SoftBreak{} | rest], question, errors),
    do: inline_errors(rest, question, errors)

  defp inline_errors([%MDEx.LineBreak{} | rest], question, errors),
    do: inline_errors(rest, question, errors)

  defp inline_errors([%MDEx.Emph{nodes: nodes} | rest], question, errors),
    do: inline_errors(nodes ++ rest, question, errors)

  defp inline_errors([%MDEx.Strong{nodes: nodes} | rest], question, errors),
    do: inline_errors(nodes ++ rest, question, errors)

  defp inline_errors([%MDEx.Link{nodes: nodes} | rest], question, errors),
    do: inline_errors(nodes ++ rest, question, errors)

  defp inline_errors([node | rest], question, errors),
    do: inline_errors(rest, question, [offender(node, question) | errors])

  # One grammar failure: what the node is, which answer it sits in.
  defp offender(node, question), do: "#{describe(node)} in the answer to \"#{question}\""

  # Friendly names for the node types an answer may not carry. The
  # generic arm names any struct the enabled grammar cannot produce
  # today, so a new mdex node type fails loudly instead of silently
  # passing.
  @offender_names %{
    MDEx.List => "a list",
    MDEx.Table => "a table",
    MDEx.CodeBlock => "a code block",
    MDEx.HtmlBlock => "raw HTML",
    MDEx.HtmlInline => "raw HTML",
    MDEx.Heading => "a heading",
    MDEx.ThematicBreak => "a thematic break",
    MDEx.BlockQuote => "a block quote",
    MDEx.Image => "an image",
    MDEx.Strikethrough => "strikethrough markup"
  }

  defp describe(node) do
    Map.get(@offender_names, node.__struct__, "unsupported markup (#{inspect(node.__struct__)})")
  end

  # ---- Plain-text reduction ----

  defp paragraph_text(%MDEx.Paragraph{nodes: nodes}), do: inline_text(nodes)

  # Images and inline HTML flatten to nothing: comrak's safe renderer
  # drops the markup and renders no text content for them, so a
  # question heading carrying one still matches its <h3> exactly.
  defp inline_text(nodes) do
    Enum.map_join(nodes, "", fn
      %MDEx.Text{literal: literal} ->
        literal

      %MDEx.Code{literal: literal} ->
        literal

      %MDEx.SoftBreak{} ->
        "\n"

      %MDEx.LineBreak{} ->
        "\n"

      %MDEx.HtmlInline{} ->
        ""

      %MDEx.Image{} ->
        ""

      %{nodes: nested} ->
        inline_text(nested)

      # coveralls-ignore-start
      # The leaf arm: every inline node the enabled grammar produces
      # inside a heading or a validated answer is enumerated above or
      # carries :nodes, so nothing reaches it. It exists so a future
      # mdex node type degrades to empty text instead of crashing the
      # boot.
      _leaf ->
        ""
        # coveralls-ignore-stop
    end)
  end
end
