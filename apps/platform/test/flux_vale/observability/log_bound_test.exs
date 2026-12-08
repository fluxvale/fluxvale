defmodule FluxVale.Observability.LogBoundTest do
  @moduledoc """
  The ADR-0049 gate: whatever an `:error` site interpolates must come
  out value-free. Each audit leak class gets a row — provider JSON
  with buyer fields, Postmark bodies quoting the rejected recipient,
  raw values riding error structs.
  """

  use ExUnit.Case, async: true

  alias FluxVale.Observability.LogBound

  # ── body_summary/1 — the provider-body contract ──

  test "a map body renders sorted key names, never a value" do
    body = %{"meta" => %{"email" => "buyer@example.com"}, "id" => "co_1", "links" => nil}

    assert LogBound.body_summary(body) == "keys=[id, links, meta]"
  end

  test "a binary body renders type and byte size" do
    body = "Unexpected 'Buyer Person <buyer@example.com>'"

    assert LogBound.body_summary(body) == "string (#{byte_size(body)} bytes)"
    refute LogBound.body_summary(body) =~ "buyer@example.com"
  end

  test "a list body renders type and item count" do
    assert LogBound.body_summary([%{"email" => "buyer@example.com"}]) == "array (1 items)"
  end

  test "scalar bodies render the type only" do
    assert LogBound.body_summary(nil) == "null body"
    assert LogBound.body_summary(true) == "boolean body"
    assert LogBound.body_summary(402) == "number body"
    assert LogBound.body_summary(:ok) == "atom body"
    assert LogBound.body_summary(self()) == "term body"
  end

  # ── bound/1 — the mailer/crash-reason contract ──

  test "a Swoosh/Postmark error tuple keeps the code, bounds the body" do
    body = "Invalid recipient 'rejected.person@example.com'"
    bounded = LogBound.bound({:error, {422, body}})

    assert bounded == {:error, {422, "<binary:#{byte_size(body)}>"}}
    refute inspect(bounded) =~ "rejected.person@example.com"
  end

  test "atoms, numbers, and clean tuples pass through untouched" do
    assert LogBound.bound({:error, :already_active}) == {:error, :already_active}
    assert LogBound.bound(422) == 422
    assert LogBound.bound(:api_error) == :api_error
  end

  test "an exception struct becomes a plain map — module and field names survive" do
    message = "failed for owner@example.com"
    bounded = LogBound.bound(%RuntimeError{message: message})

    assert bounded == %{
             module: RuntimeError,
             __exception__: true,
             message: "<binary:#{byte_size(message)}>"
           }

    assert inspect(bounded) =~ "RuntimeError"
    refute inspect(bounded) =~ "owner@example.com"
  end

  test "bound/1 stubs binary map keys — data-facing" do
    bounded = LogBound.bound(%{"a@b.com" => 1})

    assert bounded == ["<binary:7>"]
    refute inspect(bounded) =~ "@"
  end

  test "body_summary keeps schema keys verbatim — provider-schema-facing" do
    assert LogBound.body_summary(%{"a@b.com" => 1}) == "keys=[a@b.com]"
  end

  test "atom keys render as names through body_summary" do
    assert LogBound.body_summary(%{status: :paid}) == "keys=[status]"
  end

  test "a composite map key inspects in both key converters" do
    # Benign on purpose: the fallback exists so the converters answer
    # every term, and this pins the structure it emits — never a
    # redacted value.
    assert LogBound.bound(%{{:id, 1} => :x}) == ["{:id, 1}"]
    assert LogBound.body_summary(%{{:id, 1} => :x}) == "keys=[{:id, 1}]"
  end

  test "a MapSet struct bounds to a plain map that inspects clean" do
    # The reviewer's crash: MapSet's own inspect (map_size on a
    # replaced field) must never fire — the bounded form is a plain
    # map carrying :module, and its inspect is plain-map text.
    source = MapSet.new(["a@b.com"])
    bounded = LogBound.bound(source)
    text = inspect(bounded)

    assert text =~ "MapSet"
    refute text =~ "a@b.com"
    refute text =~ "Inspect.Error"
  end

  test "maps collapse to sorted key names, lists recurse" do
    # Keys follow the data-facing contract: binary keys stub, atom
    # keys render as names.
    assert LogBound.bound(%{"customer_portal_url" => "https://portal/x?token=secret"}) == [
             "<binary:19>"
           ]

    assert LogBound.bound(%{status: "paid", amount: 5}) == ["amount", "status"]
    assert LogBound.bound([1, "tw"]) == [1, "<binary:2>"]
  end

  test "a charlist collapses to a length stub — inspect never shows the text" do
    bounded = LogBound.bound(~c"secret@example.com")

    assert bounded == "<charlist:18>"
    refute inspect(bounded) =~ "@"
  end

  test "any all-integer list stubs, content aside" do
    assert LogBound.bound([104, 105]) == "<charlist:2>"
  end

  test "a mixed list stays structural" do
    assert LogBound.bound([:a, 1]) == [:a, 1]
  end

  test "an empty list stays an empty list" do
    assert LogBound.bound([]) == []
  end

  test "terms with no payload inspect as themselves" do
    ref = make_ref()

    assert LogBound.bound(self()) == inspect(self())
    assert LogBound.bound(ref) == inspect(ref)
  end
end
