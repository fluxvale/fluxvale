defmodule FluxVale.Infrastructure.Operations.ProbeInstanceClaimTest do
  @moduledoc false

  # The claim probe's wire contract (#938): one GET against the app's
  # claim endpoint — a 200 whose data.bootstrapped is true = claimed;
  # false = unclaimed; every other answer (non-200, non-JSON,
  # transport failure) is :probe_failed — fail-closed, the caller
  # refuses the wiring. HTTP is Mimic-stubbed (the probe_pocket_id
  # stance): the probe translates wires into answers, it does not
  # talk to a live app.

  use FluxVale.DataCase, async: true
  use Mimic

  alias FluxVale.Infrastructure.Operations.ProbeInstanceClaim

  @base_url "https://actual-42.instances.lvh.me"
  @path "/account/needs-bootstrap"

  # The one-request contract every test shares: the recipe's probe
  # path on the instance's URL, the ~5s budget, no redirects (a 30x
  # must read probe_failed, never be followed off-origin). base_url
  # rides the request's options (the put_base_url step applies it).
  defp expect_probe(respond) do
    expect(Req, :get, fn req, opts ->
      assert req.options.base_url == @base_url
      assert opts[:url] == @path
      assert opts[:receive_timeout] == 5_000
      assert req.options.redirect == false
      respond.()
    end)
  end

  defp bootstrapped(value) do
    {:ok,
     %Req.Response{status: 200, body: %{"status" => "ok", "data" => %{"bootstrapped" => value}}}}
  end

  test "200 with bootstrapped true = the app was claimed" do
    expect_probe(fn -> bootstrapped(true) end)

    assert ProbeInstanceClaim.call(@base_url, @path) == {:ok, :claimed}
  end

  test "200 with bootstrapped false = unclaimed — the guard refuses" do
    expect_probe(fn -> bootstrapped(false) end)

    assert ProbeInstanceClaim.call(@base_url, @path) == {:error, :unclaimed}
  end

  test "a 200 without the bootstrapped shape is :probe_failed, not a guess" do
    expect_probe(fn -> {:ok, %Req.Response{status: 200, body: "not json"}} end)
    assert ProbeInstanceClaim.call(@base_url, @path) == {:error, :probe_failed}

    expect_probe(fn ->
      {:ok, %Req.Response{status: 200, body: %{"data" => %{"bootstrapped" => "yes"}}}}
    end)

    assert ProbeInstanceClaim.call(@base_url, @path) == {:error, :probe_failed}

    expect_probe(fn -> {:ok, %Req.Response{status: 200, body: %{"other" => 1}}} end)
    assert ProbeInstanceClaim.call(@base_url, @path) == {:error, :probe_failed}
  end

  test "any non-200 answer is :probe_failed — fail-closed" do
    expect_probe(fn -> {:ok, %Req.Response{status: 503, body: "waking"}} end)
    assert ProbeInstanceClaim.call(@base_url, @path) == {:error, :probe_failed}

    expect_probe(fn -> {:ok, %Req.Response{status: 404, body: "no route"}} end)
    assert ProbeInstanceClaim.call(@base_url, @path) == {:error, :probe_failed}

    # A redirect is refused, not followed (redirect: false): following
    # a Location header could walk the probe off-origin.
    expect_probe(fn -> {:ok, %Req.Response{status: 302, body: "elsewhere"}} end)
    assert ProbeInstanceClaim.call(@base_url, @path) == {:error, :probe_failed}
  end

  test "a transport failure (timeout, refused) is :probe_failed, never a raise" do
    expect_probe(fn -> {:error, %Req.TransportError{reason: :timeout}} end)

    assert ProbeInstanceClaim.call(@base_url, @path) == {:error, :probe_failed}
  end
end
