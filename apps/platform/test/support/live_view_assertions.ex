defmodule FluxVale.TestSupport.LiveViewAssertions do
  @moduledoc """
  Bounded re-check for LiveView elements that render on a later push
  (the billing flash family, #906): `has_element?/3` reads the proxy
  document, and two once-in-hundreds assertions on `#flash-*` elements
  after `render_submit` have reported a miss with the view alive and
  no crash. The poll re-checks for a bounded deadline; the failure
  dumps the rendered DOM, so a recurrence names its cause (an error
  flash present means the save's error arm; no flash at all means the
  render path).

  Use for `assert` sites only — never `refute`: polling a refute
  weakens it. The trade is deliberate: a strict assert pinned the
  flash to the event reply's own render, while the poll accepts any
  later push inside the deadline — a regression that moves a flash
  off the event reply would pass for up to the deadline instead of
  failing (the DOM dump narrows that on the next red). Only the two
  billing files ride this today; other flash asserts stay strict
  until the unpinned transient recurs. The text-less 3-arity is the
  same surface `has_element?/3` offers and stays.
  """

  import ExUnit.Assertions, only: [flunk: 1]
  import Phoenix.LiveViewTest

  @poll_interval_ms 10
  @default_deadline_ms 1_000

  @doc """
  Asserts the `selector` (with optional `text`) is on `view`,
  re-checking for up to `deadline_ms` before flunking with the last
  rendered DOM.
  """
  def assert_element(view, selector, text \\ nil, deadline_ms \\ @default_deadline_ms)

  def assert_element(view, selector, text, deadline_ms) do
    deadline = System.monotonic_time(:millisecond) + deadline_ms

    if has_element?(view, selector, text) do
      :ok
    else
      poll_element(view, selector, text, deadline, deadline_ms)
    end
  end

  defp poll_element(view, selector, text, deadline, deadline_ms) do
    if System.monotonic_time(:millisecond) >= deadline do
      flunk("""
      expected #{describe(selector, text)} within #{deadline_ms}ms — last render:

      #{render(view)}
      """)
    end

    Process.sleep(@poll_interval_ms)

    if has_element?(view, selector, text) do
      :ok
    else
      poll_element(view, selector, text, deadline, deadline_ms)
    end
  end

  defp describe(selector, nil), do: "an element matching #{inspect(selector)}"

  defp describe(selector, text) do
    "an element matching #{inspect(selector)} with text #{inspect(text)}"
  end
end
