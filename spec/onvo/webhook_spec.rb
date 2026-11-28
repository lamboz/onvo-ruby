# frozen_string_literal: true

RSpec.describe Onvo::Webhook do
  let(:webhook_secret) { "webhook_secret_abc123" }
  let(:payload) { '{"id":"evt_123","type":"payment-intent.succeeded","data":{}}' }

  describe ".construct_event" do
    context "with a matching secret header" do
      it "returns an OnvoObject" do
        event = described_class.construct_event(payload, webhook_secret, webhook_secret)
        expect(event).to be_a(Onvo::OnvoObject)
      end

      it "parses the event type" do
        event = described_class.construct_event(payload, webhook_secret, webhook_secret)
        expect(event.type).to eq("payment-intent.succeeded")
      end

      it "converts camelCase keys in the event payload" do
        pl    = '{"id":"evt_1","type":"test","someKey":"val"}'
        event = described_class.construct_event(pl, webhook_secret, webhook_secret)
        expect(event.some_key).to eq("val")
      end
    end

    context "with a mismatched secret header" do
      it "raises SignatureVerificationError" do
        expect { described_class.construct_event(payload, "webhook_secret_wrong", webhook_secret) }
          .to raise_error(Onvo::SignatureVerificationError, /mismatch/)
      end
    end

    context "with a missing secret header" do
      it "raises SignatureVerificationError for nil header" do
        expect { described_class.construct_event(payload, nil, webhook_secret) }
          .to raise_error(Onvo::SignatureVerificationError, /No webhook secret header/)
      end

      it "raises SignatureVerificationError for an empty header" do
        expect { described_class.construct_event(payload, "  ", webhook_secret) }
          .to raise_error(Onvo::SignatureVerificationError, /No webhook secret header/)
      end
    end

    context "with no configured secret" do
      it "raises SignatureVerificationError" do
        expect { described_class.construct_event(payload, webhook_secret, nil) }
          .to raise_error(Onvo::SignatureVerificationError, /No webhook secret configured/)
      end
    end
  end

  describe Onvo::Webhook::Signature do
    describe ".verify_header!" do
      it "returns nil when the header matches the configured secret" do
        expect(described_class.verify_header!(webhook_secret, webhook_secret)).to be_nil
      end

      it "raises when the header doesn't match" do
        expect { described_class.verify_header!("webhook_secret_other", webhook_secret) }
          .to raise_error(Onvo::SignatureVerificationError, /mismatch/)
      end

      it "raises when the header and secret differ in length" do
        expect { described_class.verify_header!("short", webhook_secret) }
          .to raise_error(Onvo::SignatureVerificationError, /mismatch/)
      end
    end
  end

  # ── Signed webhooks (X-Onvo-Signature) ───────────────────────────────
  #
  # ONVO's current format (docs.onvopay.com/en/webhooks/verify-signatures):
  # `t=<unix seconds>,v1=<hex>`, v1 = HMAC-SHA256(signing secret, "<t>.<raw body>").

  describe "signed webhooks" do
    let(:signing_secret) { "whsec_test_secret" }
    let(:now) { Time.at(1_785_758_400) }
    let(:body) do
      {
        id: "evt_1", object: "event", createdAt: "2026-11-28T12:00:00Z", mode: "test", accountId: "acc_1",
        type: "checkout_session.succeeded",
        data: { object: { object: "checkout_session", id: "cs_1", subscriptionId: "sub_1",
                          metadata: { my_key: "val" }, } },
      }.to_json
    end

    def header_for(payload, secret: signing_secret, timestamp: now.to_i, extra_v1: [])
      digest = OpenSSL::HMAC.hexdigest("SHA256", secret, "#{timestamp}.#{payload}")
      ["t=#{timestamp}", "v1=#{digest}", *Array(extra_v1).map { |sig| "v1=#{sig}" }].join(",")
    end

    describe ".construct_signed_event" do
      def construct(payload = body, header = header_for(payload), **opts)
        described_class.construct_signed_event(payload, header, signing_secret, now: now, **opts)
      end

      it "returns the event with snake_case keys and the resource under data.object" do
        event = construct

        expect(event).to be_a(Onvo::OnvoObject)
        expect(event.id).to eq("evt_1")
        expect(event.type).to eq("checkout_session.succeeded")
        expect(event.data.object.subscription_id).to eq("sub_1")
        expect(event.data.object.metadata).to eq("my_key" => "val") # user metadata untouched
      end

      it "rejects a body changed after signing (even whitespace)" do
        header = header_for(body)
        expect { construct("#{body} ", header) }.to raise_error(Onvo::SignatureVerificationError, /mismatch/i)
      end

      it "rejects a signature made with a different secret" do
        expect { construct(body, header_for(body, secret: "whsec_other")) }
          .to raise_error(Onvo::SignatureVerificationError)
      end

      it "rejects timestamps more than 300 seconds away, in either direction" do
        expect { construct(body, header_for(body, timestamp: now.to_i - 301)) }
          .to raise_error(Onvo::SignatureVerificationError, /tolerance/i)
        expect { construct(body, header_for(body, timestamp: now.to_i + 301)) }
          .to raise_error(Onvo::SignatureVerificationError, /tolerance/i)
      end

      it "accepts a timestamp exactly at the tolerance edge, and honours a custom tolerance" do
        edge = header_for(body, timestamp: now.to_i - 300)
        expect { construct(body, edge) }.not_to raise_error
        expect { construct(body, edge, tolerance: 60) }.to raise_error(Onvo::SignatureVerificationError)
      end

      it "accepts a rotation delivery with two v1 values when either matches" do
        stale = "0" * 64
        expect { construct(body, header_for(body, extra_v1: stale)) }.not_to raise_error
        valid = OpenSSL::HMAC.hexdigest("SHA256", signing_secret, "#{now.to_i}.#{body}")
        expect { construct(body, "t=#{now.to_i},v1=#{stale},v1=#{valid}") }.not_to raise_error
      end

      it "accepts an upper-case hex signature" do
        valid = OpenSSL::HMAC.hexdigest("SHA256", signing_secret, "#{now.to_i}.#{body}").upcase
        expect { construct(body, "t=#{now.to_i},v1=#{valid}") }.not_to raise_error
      end

      it "rejects malformed headers" do
        ["garbage", "t=abc,v1=deadbeef", "v1=deadbeef", "t=#{now.to_i}", "t=#{now.to_i},v1="].each do |bad|
          expect { construct(body, bad) }.to raise_error(Onvo::SignatureVerificationError), bad
        end
      end

      it "rejects a missing header and a missing signing secret" do
        expect { construct(body, nil) }.to raise_error(Onvo::SignatureVerificationError, /header/i)
        expect { described_class.construct_signed_event(body, header_for(body), nil, now: now) }
          .to raise_error(Onvo::SignatureVerificationError, /secret/i)
      end

      it "does not parse (or raise JSON errors for) a payload whose signature is invalid" do
        expect { construct("not json", "t=#{now.to_i},v1=#{"0" * 64}") }
          .to raise_error(Onvo::SignatureVerificationError)
      end

      it "raises JSON::ParserError for a correctly signed body that is not JSON" do
        junk = "not json"
        expect { construct(junk, header_for(junk)) }.to raise_error(JSON::ParserError)
      end
    end

    describe ".construct_event_from_request" do
      let(:legacy_secret) { "webhook_secret_legacy" }
      let(:legacy_body) { '{"id":"evt_old","type":"checkout-session.succeeded","data":{"subscriptionId":"sub_1"}}' }

      def from_request(payload, headers)
        described_class.construct_event_from_request(payload, headers, signing_secret: signing_secret,
                                                                       webhook_secret: legacy_secret, now: now,)
      end

      it "verifies the signed format when X-Onvo-Signature is present" do
        event = from_request(body, { "X-Onvo-Signature" => header_for(body) })
        expect(event.type).to eq("checkout_session.succeeded")
      end

      it "verifies the legacy format when only X-Webhook-Secret is present" do
        event = from_request(legacy_body, { "X-Webhook-Secret" => legacy_secret })
        expect(event.type).to eq("checkout-session.succeeded")
        expect(event.data.subscription_id).to eq("sub_1")
      end

      it "reads Rack-style header names too" do
        event = from_request(body, { "HTTP_X_ONVO_SIGNATURE" => header_for(body) })
        expect(event.id).to eq("evt_1")
      end

      it "NEVER falls back to the legacy secret when a signature header is present but invalid (no downgrade)" do
        headers = { "X-Onvo-Signature" => "t=#{now.to_i},v1=#{"0" * 64}", "X-Webhook-Secret" => legacy_secret }
        expect { from_request(legacy_body, headers) }.to raise_error(Onvo::SignatureVerificationError)
      end

      it "raises when neither header is present" do
        expect { from_request(body, {}) }.to raise_error(Onvo::SignatureVerificationError, /header/i)
      end
    end
  end
end
