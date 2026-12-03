defmodule FluxValeWeb.TurnstileTest do
  @moduledoc """
  The Turnstile verifier's contract (#967): the siteverify wire
  translation into its three answers (`:ok`, `{:error, :invalid}`,
  `{:error, :unreachable}`), the blank-token no-network
  short-circuit, `configured?/0`'s arms, and the one shared refusal
  sentence. HTTP is Mimic-stubbed (the HitPay/Dodo pattern) — the
  suite never calls Cloudflare.
  """

  # async: false — tests stub the global :turnstile app-env block and
  # the Req seam (capture and restore below); siblings must not read
  # a half-stubbed config or a stubbed client.
  use ExUnit.Case, async: false
  use Mimic

  alias FluxValeWeb.Turnstile

  # Cloudflare's public testing constants (docs, not secrets): this
  # sitekey always passes; the always-fails dummy secret exists for a
  # real-network lane this suite does not ride.
  @site_key "1x00000000000000000000AA"
  @secret_key "1x0000000000000000000000000000000AA"
  @token "XXXX.DUMMY.TOKEN.XXXX"
  @verify_url "https://challenges.cloudflare.com/turnstile/v0/siteverify"

  setup do
    original = Application.get_env(:flux_vale, :turnstile)

    Application.put_env(:flux_vale, :turnstile,
      site_key: @site_key,
      secret_key: @secret_key
    )

    on_exit(fn -> Application.put_env(:flux_vale, :turnstile, original) end)
    :ok
  end

  describe "verify/1" do
    test "posts the secret and token to siteverify and answers :ok on success" do
      expect(Req, :post, fn req, opts ->
        # The whole attempt is bounded (review round 1): connect, the
        # response as a whole, and each read ride the same 5s ceiling.
        assert req.options[:connect_options][:timeout] == 5_000
        assert req.options[:request_timeout] == 5_000
        assert req.options[:receive_timeout] == 5_000
        # Fail-closed posture: a stalled siteverify times out, no resend.
        assert req.options[:retry] == false
        assert opts[:url] == @verify_url
        assert opts[:form] == [{"secret", @secret_key}, {"response", @token}]

        {:ok, %{status: 200, body: %{"success" => true}}}
      end)

      assert :ok = Turnstile.verify(@token)
    end

    test "answers {:error, :invalid} when siteverify answers success: false" do
      stub(Req, :post, fn _req, _opts ->
        {:ok,
         %{
           status: 200,
           body: %{"success" => false, "error-codes" => ["invalid-input-response"]}
         }}
      end)

      assert {:error, :invalid} = Turnstile.verify(@token)
    end

    test "answers {:error, :unreachable} on a non-200 (fail closed)" do
      stub(Req, :post, fn _req, _opts ->
        {:ok, %{status: 503, body: %{"error-codes" => ["service-unavailable"]}}}
      end)

      assert {:error, :unreachable} = Turnstile.verify(@token)
    end

    test "answers {:error, :unreachable} on a transport error (fail closed)" do
      stub(Req, :post, fn _req, _opts ->
        {:error, %Req.TransportError{reason: :econnrefused}}
      end)

      assert {:error, :unreachable} = Turnstile.verify(@token)
    end

    test "refuses a blank or missing token with no network call" do
      stub(Req, :post, fn _req, _opts -> flunk("a blank token must not reach siteverify") end)

      assert {:error, :invalid} = Turnstile.verify("")
      assert {:error, :invalid} = Turnstile.verify(nil)
    end
  end

  describe "configured?/0" do
    test "true when the site key is present" do
      assert Turnstile.configured?()
    end

    test "false on a blank or nil site key" do
      Application.put_env(:flux_vale, :turnstile, site_key: "", secret_key: @secret_key)
      refute Turnstile.configured?()

      Application.put_env(:flux_vale, :turnstile, site_key: nil, secret_key: @secret_key)
      refute Turnstile.configured?()
    end

    test "false when the block is absent" do
      Application.delete_env(:flux_vale, :turnstile)

      refute Turnstile.configured?()
    end
  end

  describe "refusal_copy/0" do
    test "the one sentence both transports flash" do
      assert Turnstile.refusal_copy() ==
               "We couldn't verify the form. Please wait a moment and try again."
    end
  end
end
