# frozen_string_literal: true

module Onvo
  # Handles incoming webhook events from Onvo.
  #
  # ONVO has two webhook formats (docs.onvopay.com/en/webhooks):
  #
  # * **Signed** (current; the only format new endpoints can be created with).
  #   Each delivery carries `X-Onvo-Signature: t=<unix seconds>,v1=<hex>`, where
  #   `v1` is the hex HMAC-SHA256 of `"<t>.<raw body>"` keyed with the endpoint's
  #   signing secret (`whsec_...`). Deliveries whose timestamp is more than 300 s
  #   from your clock are rejected (replay protection), and while a secret is
  #   being rotated the header carries two `v1` values, either of which may match.
  #   The event is `{ id, object: "event", createdAt, mode, accountId, type,
  #   data: { object: { ...resource... } } }` with underscore type names such as
  #   `checkout_session.succeeded` and `subscription_renewal.succeeded`.
  #   Verify it with {Webhook.construct_signed_event}.
  #
  # * **Legacy** (existing endpoints keep working). ONVO does not sign the
  #   payload; it sends the endpoint's secret verbatim in `X-Webhook-Secret`
  #   and verification is a constant-time comparison. The body is
  #   `{ type, data: { ...resource... } }` with hyphenated type names such as
  #   `checkout-session.succeeded`. Verify it with {Webhook.construct_event}.
  #
  # If one endpoint may receive both (for example while migrating), use
  # {Webhook.construct_event_from_request}: it picks the format from the headers
  # and never falls back to the weaker legacy check when a signature is present.
  #
  # Signed example:
  #
  #   payload = request.body.read   # the raw body, byte for byte
  #   header  = request.env["HTTP_X_ONVO_SIGNATURE"]
  #   secret  = ENV["ONVO_WEBHOOK_SIGNING_SECRET"]
  #
  #   begin
  #     event = Onvo::Webhook.construct_signed_event(payload, header, secret)
  #   rescue Onvo::SignatureVerificationError => e
  #     # Missing/invalid/stale signature — reject the request (HTTP 400)
  #   end
  #
  #   case event.type
  #   when "checkout_session.succeeded"      then event.data.object.subscription_id
  #   when "subscription_renewal.succeeded"  then ...
  #   when "subscription_renewal.failed"     then ...
  #   end
  #
  # Legacy example:
  #
  #   payload        = request.body.read
  #   secret_header  = request.env["HTTP_X_WEBHOOK_SECRET"]
  #   webhook_secret = ENV["ONVO_WEBHOOK_SECRET"]
  #
  #   event = Onvo::Webhook.construct_event(payload, secret_header, webhook_secret)
  #   case event.type
  #   when "payment-intent.succeeded"       then ...
  #   when "checkout-session.succeeded"     then ...
  #   when "subscription.renewal.succeeded" then ...
  #   end
  module Webhook
    # Verify the webhook secret header, parse the payload, and return an OnvoObject.
    #
    # @param payload [String] raw request body
    # @param secret_header [String] value of the X-Webhook-Secret header
    # @param webhook_secret [String] the endpoint's secret, as configured in the ONVO Dashboard
    # @return [OnvoObject] parsed event
    def self.construct_event(payload, secret_header, webhook_secret)
      Signature.verify_header!(secret_header, webhook_secret)
      data       = JSON.parse(payload)
      normalized = Util.deep_snake_keys(data)
      OnvoObject.construct_from(normalized)
    end

    # ONVO's documented tolerance for the signed-format timestamp, in seconds.
    TIMESTAMP_TOLERANCE = 300

    # Verify a signed-format delivery (`X-Onvo-Signature`), then parse it.
    #
    # The signature is checked against the RAW body before anything is parsed.
    #
    # @param payload [String] raw request body, exactly as received
    # @param signature_header [String] value of the X-Onvo-Signature header
    # @param signing_secret [String] the endpoint's signing secret (`whsec_...`)
    # @param tolerance [Integer] max allowed distance, in seconds, between the
    #   signed timestamp and +now+ (default {TIMESTAMP_TOLERANCE})
    # @param now [Time] the clock to compare against (injectable for tests)
    # @raise [SignatureVerificationError] when the header is missing/malformed,
    #   the timestamp is outside the tolerance, or no signature matches
    # @raise [JSON::ParserError] when a correctly signed body is not valid JSON
    # @return [OnvoObject] the event, with snake_case keys
    def self.construct_signed_event(payload, signature_header, signing_secret,
                                    tolerance: TIMESTAMP_TOLERANCE, now: Time.now)
      Signature.verify_signed_header!(payload, signature_header, signing_secret, tolerance: tolerance, now: now)
      parse_event(payload)
    end

    # Verify a delivery in whichever format its headers indicate.
    #
    # `X-Onvo-Signature` present => signed format, and a failure there is final:
    # it is never retried as a legacy delivery (that would let an attacker
    # downgrade to the weaker static-secret check). Otherwise `X-Webhook-Secret`
    # => legacy format. Neither => SignatureVerificationError.
    #
    # @param headers [#[]] request headers; both "X-Onvo-Signature" and the Rack
    #   env style "HTTP_X_ONVO_SIGNATURE" are looked up
    # @param signed_options [Hash] optional +tolerance:+ and +now:+, forwarded to
    #   {construct_signed_event} (signed deliveries only)
    # @return [OnvoObject] the event
    def self.construct_event_from_request(payload, headers, signing_secret: nil, webhook_secret: nil,
                                          **signed_options)
      signature = header_value(headers, "X-Onvo-Signature")
      return construct_signed_event(payload, signature, signing_secret, **signed_options) if present?(signature)

      legacy = header_value(headers, "X-Webhook-Secret")
      return construct_event(payload, legacy, webhook_secret) if present?(legacy)

      raise SignatureVerificationError, "No X-Onvo-Signature or X-Webhook-Secret header present"
    end

    def self.parse_event(payload)
      OnvoObject.construct_from(Util.deep_snake_keys(JSON.parse(payload)))
    end
    private_class_method :parse_event

    def self.header_value(headers, name)
      headers[name] || headers["HTTP_#{name.upcase.tr("-", "_")}"]
    end
    private_class_method :header_value

    def self.present?(value)
      !(value.nil? || value.to_s.strip.empty?)
    end
    private_class_method :present?

    # Webhook secret verification.
    module Signature
      # Verify the X-Webhook-Secret header against the configured secret.
      #
      # @raise [SignatureVerificationError] on any verification failure
      # @return [nil]
      def self.verify_header!(secret_header, webhook_secret)
        raise SignatureVerificationError, "No webhook secret header present" if blank?(secret_header)
        raise SignatureVerificationError, "No webhook secret configured" if blank?(webhook_secret)
        raise SignatureVerificationError, "Webhook secret mismatch" unless secure_compare?(secret_header,
                                                                                           webhook_secret,)

        nil
      end

      # Verify a signed-format `X-Onvo-Signature` header: `t=<unix>,v1=<hex>[,v1=<hex>]`.
      #
      # @raise [SignatureVerificationError] on any verification failure
      # @return [nil]
      def self.verify_signed_header!(payload, header, signing_secret, tolerance: TIMESTAMP_TOLERANCE, now: Time.now)
        raise SignatureVerificationError, "No signature header present" if blank?(header)
        raise SignatureVerificationError, "No signing secret configured" if blank?(signing_secret)

        timestamp, signatures = parse_signed_header(header)
        if (now.to_i - timestamp).abs > tolerance
          raise SignatureVerificationError, "Timestamp outside the #{tolerance}s tolerance"
        end

        expected = OpenSSL::HMAC.hexdigest("SHA256", signing_secret, "#{timestamp}.#{payload}")
        # Every v1 is compared (no early exit), each in constant time.
        matches = signatures.map { |signature| secure_compare?(expected, signature) }
        raise SignatureVerificationError, "Signature mismatch" unless matches.any?

        nil
      end

      # @return [Array(Integer, Array<String>)] the timestamp and the v1 signatures
      def self.parse_signed_header(header)
        pairs = header.to_s.split(",").map { |part| part.strip.split("=", 2) }
        timestamp = pairs.find { |key, _| key == "t" }&.last
        signatures = pairs.select { |key, value| key == "v1" && !value.to_s.empty? }.map { |_, value| value.downcase }

        unless timestamp.to_s.match?(/\A\d+\z/) && signatures.any?
          raise SignatureVerificationError, "Malformed X-Onvo-Signature header"
        end

        [timestamp.to_i, signatures]
      end
      private_class_method :parse_signed_header

      def self.blank?(value)
        value.nil? || value.strip.empty?
      end
      private_class_method :blank?

      # Constant-time string comparison to prevent timing attacks.
      def self.secure_compare?(str_a, str_b)
        return false unless str_a.bytesize == str_b.bytesize

        l = str_a.unpack("C*")
        r = 0
        str_b.each_byte { |byte| r |= byte ^ l.shift }
        r.zero?
      end
      private_class_method :secure_compare?
    end
  end
end
