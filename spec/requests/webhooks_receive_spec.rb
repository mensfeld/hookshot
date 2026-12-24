# frozen_string_literal: true

require "rails_helper"

RSpec.describe "POST /webhooks/receive" do
  describe "routing" do
    let(:payload) { { event: "test.event" }.to_json }
    let!(:target) { create(:target, active: true) }

    it "stores the webhook and enqueues its routing without creating deliveries in the request" do
      expect {
        post "/webhooks/receive", params: payload, headers: { "CONTENT_TYPE" => "application/json" }
      }.to change(Webhook, :count).by(1)

      expect(response).to have_http_status(:ok)
      expect(Delivery.count).to eq(0)
      expect(RouteWebhookJob).to have_been_enqueued.with(Webhook.last.id)
      expect(DispatchJob).not_to have_been_enqueued
    end

    it "creates the deliveries when the routing job runs" do
      post "/webhooks/receive", params: payload, headers: { "CONTENT_TYPE" => "application/json" }

      expect { perform_enqueued_jobs(only: RouteWebhookJob) }.to change(Delivery, :count).by(1)
      expect(Delivery.last).to have_attributes(webhook: Webhook.last, target: target, status: "pending")
      expect(DispatchJob).to have_been_enqueued.with(Delivery.last.id, Delivery.last.target_id)
    end
  end

  describe "webhook reception" do
    # Checks deliveries right after the request, so the routing job (enqueued by the request) runs inline.
    around { |example| perform_enqueued_jobs(only: RouteWebhookJob) { example.run } }

    let(:payload) { { event: "test.event", data: { id: 1 } }.to_json }

    it "creates a webhook record" do
      expect {
        post "/webhooks/receive", params: payload, headers: { "CONTENT_TYPE" => "application/json" }
      }.to change(Webhook, :count).by(1)

      expect(response).to have_http_status(:ok)
    end

    it "stores the payload" do
      post "/webhooks/receive", params: payload, headers: { "CONTENT_TYPE" => "application/json" }

      webhook = Webhook.last
      expect(webhook.payload).to eq(payload)
    end

    it "stores the content type" do
      post "/webhooks/receive", params: payload, headers: { "CONTENT_TYPE" => "application/json" }

      webhook = Webhook.last
      expect(webhook.content_type).to eq("application/json")
    end

    it "stores the source IP" do
      post "/webhooks/receive", params: payload, headers: { "CONTENT_TYPE" => "application/json" }

      webhook = Webhook.last
      expect(webhook.source_ip).to be_present
    end

    it "stores headers" do
      post "/webhooks/receive", params: payload, headers: {
        "CONTENT_TYPE" => "application/json",
        "HTTP_X_API_KEY" => "test-key"
      }

      webhook = Webhook.last
      expect(webhook.headers).to include("HTTP_X_API_KEY" => "test-key")
    end

    context "with active targets" do
      let!(:target) { create(:target, active: true) }

      it "creates pending deliveries" do
        expect {
          post "/webhooks/receive", params: payload, headers: { "CONTENT_TYPE" => "application/json" }
        }.to change(Delivery, :count).by(1)

        delivery = Delivery.last
        expect(delivery.status).to eq("pending")
        expect(delivery.target).to eq(target)
      end

      it "enqueues dispatch jobs" do
        expect {
          post "/webhooks/receive", params: payload, headers: { "CONTENT_TYPE" => "application/json" }
        }.to have_enqueued_job(DispatchJob)
      end
    end

    context "with inactive targets" do
      let!(:target) { create(:target, :inactive) }

      it "does not create deliveries for inactive targets" do
        expect {
          post "/webhooks/receive", params: payload, headers: { "CONTENT_TYPE" => "application/json" }
        }.not_to change(Delivery, :count)
      end
    end

    context "with target filters" do
      let!(:target) { create(:target, active: true) }

      before do
        create(:filter, :header_equals, target: target, field: "X-Api-Key", value: "secret")
      end

      it "creates filtered delivery when filter fails" do
        post "/webhooks/receive", params: payload, headers: {
          "CONTENT_TYPE" => "application/json",
          "HTTP_X_API_KEY" => "wrong-key"
        }

        delivery = Delivery.last
        expect(delivery.status).to eq("filtered")
      end

      it "creates pending delivery when filter passes" do
        post "/webhooks/receive", params: payload, headers: {
          "CONTENT_TYPE" => "application/json",
          "HTTP_X_API_KEY" => "secret"
        }

        delivery = Delivery.last
        expect(delivery.status).to eq("pending")
      end
    end

    context "with multi-byte UTF-8 characters in the payload" do
      let(:message) { "explicit [git] name/email) — use as-is, don't overwrite." }
      let(:payload) { { message: message }.to_json }

      it "creates the webhook without raising an encoding error" do
        expect {
          post "/webhooks/receive", params: payload, headers: { "CONTENT_TYPE" => "application/json" }
        }.to change(Webhook, :count).by(1)

        expect(response).to have_http_status(:ok)
      end

      it "preserves the multi-byte characters" do
        post "/webhooks/receive", params: payload, headers: { "CONTENT_TYPE" => "application/json" }

        expect(Webhook.last.display_payload).to include("—")
      end
    end

    context "with invalid UTF-8 byte sequences in the raw body" do
      let(:invalid_payload) { "note: broken \xE2 sequence".b }

      it "does not raise an encoding error" do
        expect {
          post "/webhooks/receive", params: invalid_payload, headers: { "CONTENT_TYPE" => "application/octet-stream" }
        }.not_to raise_error
      end

      it "stores the payload bytes unchanged" do
        post "/webhooks/receive", params: invalid_payload, headers: { "CONTENT_TYPE" => "application/octet-stream" }

        expect(response).to have_http_status(:ok)
        expect(Webhook.last.payload.b).to eq(invalid_payload)
      end
    end

    context "with a body that is not valid UTF-8" do
      let!(:target) { create(:target, url: "https://target.example.com/hook") }

      before { stub_request(:post, target.url).to_return(status: 200) }

      {
        "a gzip body" => [ "application/octet-stream", Zlib.gzip("hello hookshot") ],
        "a Latin-1 body" => [ "text/plain; charset=iso-8859-1", "caf\xE9".b ],
        "a Latin-1 JSON body" => [ "application/json", %({"name":"Jos\xE9"}).b ],
        "a JSON body with an invalid UTF-8 key" => [ "application/json", %({"\xFF":1}).b ]
      }.each do |name, (content_type, body)|
        it "stores and relays #{name} byte for byte" do
          perform_enqueued_jobs do
            post "/webhooks/receive", params: body, headers: { "CONTENT_TYPE" => content_type }
          end

          expect(response).to have_http_status(:ok)
          expect(Webhook.last.reload.payload.b).to eq(body)
          expect(WebMock).to have_requested(:post, target.url).with { |req| req.body.b == body }.once
        end
      end

      it "relays a JSON body with invalid bytes through a payload filter" do
        body = %({"event":"caf\xE9"}).b
        create(:filter, target: target, filter_type: :payload, field: "$.event", operator: :regex, value: "caf")

        perform_enqueued_jobs do
          post "/webhooks/receive", params: body, headers: { "CONTENT_TYPE" => "text/plain" }
        end

        expect(response).to have_http_status(:ok)
        expect(WebMock).to have_requested(:post, target.url).with { |req| req.body.b == body }.once
      end
    end

    context "with invalid UTF-8 byte sequences in a header value" do
      let(:invalid_header) { "broken \xE2 header".b }

      it "does not raise an encoding error" do
        expect {
          post "/webhooks/receive", params: payload, headers: {
            "CONTENT_TYPE" => "application/json",
            "HTTP_X_CUSTOM" => invalid_header
          }
        }.not_to raise_error

        expect(response).to have_http_status(:ok)
      end
    end

    context "with a malformed JSON body" do
      let(:malformed_payload) { '{"broken": ' }

      it "stores the body unchanged and answers 200" do
        expect {
          post "/webhooks/receive", params: malformed_payload, headers: { "CONTENT_TYPE" => "application/json" }
        }.to change(Webhook, :count).by(1)

        expect(response).to have_http_status(:ok)
        expect(Webhook.last.payload).to eq(malformed_payload)
        expect(Webhook.last.content_type).to eq("application/json")
      end
    end

    context "with a malformed form or multipart body" do
      {
        "an invalid percent-escape" => [ "a=%zz", "application/x-www-form-urlencoded" ],
        "an invalid UTF-8 percent-escape" => [ "a=%FF", "application/x-www-form-urlencoded" ],
        "parameters nested too deep" => [ "a#{"[b]" * 101}=1", "application/x-www-form-urlencoded" ],
        "a broken multipart boundary" => [ "--xyz\r\nbroken", "multipart/form-data; boundary=xyz" ]
      }.each do |kind, (body, content_type)|
        it "stores the body unchanged and answers 200 for #{kind}" do
          expect {
            post "/webhooks/receive", params: body, headers: { "CONTENT_TYPE" => content_type }
          }.to change(Webhook, :count).by(1)

          expect(response).to have_http_status(:ok)
          expect(Webhook.last.payload).to eq(body)
          expect(Webhook.last.content_type).to eq(content_type)
        end
      end

      it "stores the body unchanged and answers 200 for a malformed query string" do
        expect {
          post "/webhooks/receive",
            params: "a=1",
            headers: { "CONTENT_TYPE" => "application/x-www-form-urlencoded" },
            env: { "QUERY_STRING" => "a=%zz" }
        }.to change(Webhook, :count).by(1)

        expect(response).to have_http_status(:ok)
        expect(Webhook.last.payload).to eq("a=1")
      end
    end

    context "with oversized payload" do
      before do
        stub_const("Webhooks::ReceiveController::MAX_PAYLOAD_SIZE", 100)
      end

      it "rejects the request" do
        large_payload = "x" * 200
        post "/webhooks/receive", params: large_payload, headers: { "CONTENT_TYPE" => "text/plain" }

        expect(response).to have_http_status(:payload_too_large)
      end
    end
  end

  describe "endpoints" do
    # Checks deliveries right after the request, so the routing job (enqueued by the request) runs inline.
    around { |example| perform_enqueued_jobs(only: RouteWebhookJob) { example.run } }

    let(:payload) { { action: "opened" }.to_json }
    let(:json) { { "CONTENT_TYPE" => "application/json" } }
    let(:deploys) { create(:endpoint, name: "Deploys", slug: "deploys") }
    let(:issues) { create(:endpoint, name: "Issues", slug: "issues") }
    let!(:legacy_target) { create(:target, name: "Legacy") }
    let!(:deploys_target) { create(:target, name: "Deploy bot", endpoints: [ deploys ]) }
    let!(:issues_target) { create(:target, name: "Issue tracker", endpoints: [ issues ]) }

    def delivered_target_names
      Delivery.where(webhook: Webhook.last).map { |delivery| delivery.target.name }
    end

    it "routes the plain receive URL to the default endpoint's targets" do
      post "/webhooks/receive", params: payload, headers: json

      expect(response).to have_http_status(:ok)
      expect(Webhook.last.endpoint).to eq(Endpoint.default)
      expect(delivered_target_names).to eq([ "Legacy" ])
    end

    it "routes an endpoint URL only to that endpoint's targets" do
      post "/webhooks/receive/deploys", params: payload, headers: json

      expect(response).to have_http_status(:ok)
      expect(Webhook.last.endpoint).to eq(deploys)
      expect(delivered_target_names).to eq([ "Deploy bot" ])
    end

    it "routes identical payloads differently depending on the URL" do
      post "/webhooks/receive/deploys", params: payload, headers: json
      post "/webhooks/receive/issues", params: payload, headers: json

      expect(Delivery.joins(:target).pluck("targets.name")).to contain_exactly("Deploy bot", "Issue tracker")
    end

    it "accepts the default endpoint by its slug too" do
      post "/webhooks/receive/default", params: payload, headers: json

      expect(delivered_target_names).to eq([ "Legacy" ])
    end

    it "answers 404 for an unknown endpoint and stores nothing" do
      expect { post "/webhooks/receive/nope", params: payload, headers: json }
        .not_to change(Webhook, :count)

      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq("error" => "Unknown endpoint")
    end

    it "answers 404 for an inactive endpoint and stores nothing" do
      deploys.update!(active: false)

      expect { post "/webhooks/receive/deploys", params: payload, headers: json }
        .not_to change(Webhook, :count)
      expect(response).to have_http_status(:not_found)
    end

    it "answers 404 on the plain URL when the default endpoint is inactive" do
      Endpoint.default.update!(active: false)

      expect { post "/webhooks/receive", params: payload, headers: json }.not_to change(Webhook, :count)
      expect(response).to have_http_status(:not_found)
    end

    it "still rejects oversized payloads before looking up the endpoint" do
      stub_const("Webhooks::ReceiveController::MAX_PAYLOAD_SIZE", 10)

      post "/webhooks/receive/nope", params: payload, headers: json

      expect(response).to have_http_status(:payload_too_large)
    end

    it "matches slugs the way they are normalized (case-insensitive, underscores as dashes)" do
      post "/webhooks/receive/Deploys", params: payload, headers: json
      expect(response).to have_http_status(:ok)
      expect(Webhook.last.endpoint).to eq(deploys)

      create(:endpoint, slug: "issue-comments")
      post "/webhooks/receive/issue_comments", params: payload, headers: json
      expect(response).to have_http_status(:ok)
    end

    it "still applies each target's filters" do
      create(:filter, target: deploys_target, filter_type: :payload, field: "$.action", operator: :equals, value: "closed")

      post "/webhooks/receive/deploys", params: payload, headers: json

      expect(Delivery.find_by(target: deploys_target)).to be_filtered
    end

    it "ignores an endpoint_slug key in the body of the plain URL" do
      post "/webhooks/receive", params: { endpoint_slug: "deploys" }.to_json, headers: json

      expect(response).to have_http_status(:ok)
      expect(Webhook.last.endpoint).to eq(Endpoint.default)
      expect(delivered_target_names).to eq([ "Legacy" ])
    end

    it "ignores an unknown endpoint_slug key in the body of the plain URL" do
      expect { post "/webhooks/receive", params: { endpoint_slug: "nope" }.to_json, headers: json }
        .to change(Webhook, :count).by(1)

      expect(response).to have_http_status(:ok)
      expect(Webhook.last.endpoint).to eq(Endpoint.default)
    end

    it "ignores an endpoint_slug form field on the plain URL" do
      post "/webhooks/receive", params: { endpoint_slug: "deploys" }

      expect(response).to have_http_status(:ok)
      expect(Webhook.last.endpoint).to eq(Endpoint.default)
    end

    it "ignores an endpoint_slug query parameter on the plain URL" do
      post "/webhooks/receive?endpoint_slug=deploys", params: payload, headers: json

      expect(response).to have_http_status(:ok)
      expect(Webhook.last.endpoint).to eq(Endpoint.default)
      expect(delivered_target_names).to eq([ "Legacy" ])
    end

    it "takes the endpoint from the URL path over a body or query endpoint_slug" do
      post "/webhooks/receive/deploys?endpoint_slug=issues", params: { endpoint_slug: "issues" }.to_json, headers: json

      expect(response).to have_http_status(:ok)
      expect(Webhook.last.endpoint).to eq(deploys)
      expect(delivered_target_names).to eq([ "Deploy bot" ])
    end

    it "stores and forwards a malformed JSON body on an endpoint URL" do
      post "/webhooks/receive/deploys", params: '{"broken": ', headers: json

      expect(response).to have_http_status(:ok)
      expect(Webhook.last.payload).to eq('{"broken": ')
      expect(delivered_target_names).to eq([ "Deploy bot" ])
    end

    it "stores and forwards a malformed form body on an endpoint URL" do
      post "/webhooks/receive/deploys", params: "a=%zz", headers: { "CONTENT_TYPE" => "application/x-www-form-urlencoded" }

      expect(response).to have_http_status(:ok)
      expect(Webhook.last.payload).to eq("a=%zz")
      expect(Webhook.last.endpoint).to eq(deploys)
      expect(delivered_target_names).to eq([ "Deploy bot" ])
    end

    it "stores webhooks for an endpoint without targets without forwarding them" do
      create(:endpoint, slug: "quiet")

      expect { post "/webhooks/receive/quiet", params: payload, headers: json }.to change(Webhook, :count).by(1)
      expect(response).to have_http_status(:ok)
      expect(Delivery.where(webhook: Webhook.last)).to be_empty
    end
  end

  describe "on a database built from the schema (no default endpoint yet)" do
    it "creates the default endpoint on first use of the plain URL" do
      expect(Endpoint.count).to eq(0)

      expect { post "/webhooks/receive", params: "{}", headers: { "CONTENT_TYPE" => "application/json" } }
        .to change(Endpoint, :count).by(1)
      expect(response).to have_http_status(:ok)
      expect(Webhook.last.endpoint).to be_default
    end
  end

  describe "signature verification" do
    let(:payload) { { action: "opened" }.to_json }
    let!(:endpoint) { create(:endpoint, slug: "github", verification_provider: "github", signing_secrets: "s3cret") }
    let(:signature) { "sha256=#{OpenSSL::HMAC.hexdigest('sha256', 's3cret', payload)}" }

    def deliver(signature_header)
      headers = { "CONTENT_TYPE" => "application/json" }
      headers["X-Hub-Signature-256"] = signature_header if signature_header
      post "/webhooks/receive/github", params: payload, headers: headers
    end

    it "stores and routes a correctly signed webhook" do
      expect { deliver(signature) }.to change(Webhook, :count).by(1)

      expect(response).to have_http_status(:ok)
      expect(RouteWebhookJob).to have_been_enqueued.with(Webhook.last.id)
      expect(endpoint.reload.verification_failures_count).to eq(0)
    end

    [ [ "a wrong", "sha256=#{'0' * 64}" ], [ "a missing", nil ] ].each do |label, header|
      it "answers 401 to #{label} signature, stores nothing and counts the failure" do
        expect { deliver(header) }.not_to change(Webhook, :count)

        expect(response).to have_http_status(:unauthorized)
        expect(response.parsed_body).to eq("error" => "Invalid signature")
        expect(RouteWebhookJob).not_to have_been_enqueued
        expect(endpoint.reload).to have_attributes(verification_failures_count: 1, last_verification_failed_at: be_present)
      end
    end

    it "keeps accepting unsigned webhooks on endpoints without verification" do
      expect {
        post "/webhooks/receive", params: payload, headers: { "CONTENT_TYPE" => "application/json" }
      }.to change(Webhook, :count).by(1)

      expect(response).to have_http_status(:ok)
    end
  end
end
