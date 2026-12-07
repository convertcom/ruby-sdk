# frozen_string_literal: true

require "spec_helper"

# CAP-10: Client#request_config makes up to 3 attempts (sleeps 0.1 s, 0.3 s) and retries
# only a transport failure or a 5xx. No store, a capturing sink, +sleep+ stubbed on the client.
RSpec.describe "ConvertSdk::Client config fetch retry (CAP-10)" do
  let(:sink) { CapturingSink.new }
  let(:sleeps) { [] }
  let(:config_url) { %r{\A#{Regexp.escape(HttpStubs::CONFIG_HOST)}/config/sdk-key-1(\?.*)?\z}o }
  let(:config_body) { JSON.generate(vendored_config) }

  before do
    recorded = sleeps
    allow_any_instance_of(ConvertSdk::Client).to receive(:sleep) { |_client, seconds| recorded << seconds }
    ConvertSdk::ApiManager.reset_config_by_experience_cache_for_tests!
  end

  after { ConvertSdk::ApiManager.reset_config_by_experience_cache_for_tests! }

  def create(**options)
    ConvertSdk.create(sdk_key: "sdk-key-1", config_endpoint: HttpStubs::CONFIG_HOST, sink: sink, **options)
  end

  def ok_config
    { status: 200, body: config_body, headers: json_headers }
  end

  def service_unavailable
    { status: 503, body: "{}", headers: json_headers }
  end

  def requests_made
    WebMock::RequestRegistry.instance.requested_signatures.hash.values.sum
  end

  def lines_at(level)
    sink.entries.filter_map { |entry_level, message| message if entry_level == level }
  end

  describe "initial load" do
    it "recovers from a timeout then a 503 on the third attempt, firing READY once" do
      stub_request(:get, config_url)
        .to_timeout.then
        .to_return(service_unavailable).then
        .to_return(ok_config)
      client = create
      ready = 0
      client.on(ConvertSdk::SystemEvents::READY) { ready += 1 }

      expect(requests_made).to eq(3)
      expect(client.config_available?).to be(true)
      expect(client.data_manager.account_id).to eq("10022898")
      expect(ready).to eq(1)
      expect(lines_at(:warn).size).to eq(2)
      errors = lines_at(:error)
      expect(errors.size).to eq(1)
      expect(errors.first).to match(/HttpClient#request: request failed/)
      expect(sleeps).to eq([0.1, 0.3])
    end

    it "makes 3 attempts on a persistent 503 and then continues without config" do
      stub_request(:get, config_url).to_return(service_unavailable)
      client = create

      expect(requests_made).to eq(3)
      expect(client.config_available?).to be(false)
      warns = lines_at(:warn)
      expect(warns.size).to eq(3)
      expect(warns.grep(/config fetch failed \(status 503\); continuing without config/).size).to eq(1)
      expect(sleeps).to eq([0.1, 0.3])
    end

    it "treats a 404 as final and makes exactly 1 request" do
      stub_request(:get, config_url)
        .to_return(status: 404, body: "{}", headers: json_headers).then
        .to_return(ok_config)
      client = create

      expect(requests_made).to eq(1)
      expect(client.config_available?).to be(false)
      expect(sleeps).to be_empty
    end

    it "treats a 200 with a non-object body as final and makes exactly 1 request" do
      stub_request(:get, config_url)
        .to_return(status: 200, body: "[1, 2, 3]", headers: json_headers).then
        .to_return(ok_config)
      client = create

      expect(requests_made).to eq(1)
      expect(client.config_available?).to be(false)
      expect(sleeps).to be_empty
    end

    it "never logs the debug_token across retried attempts" do
      token = "tok-secret-9f3a7c"
      stub_request(:get, config_url)
        .to_timeout.then
        .to_return(service_unavailable).then
        .to_return(ok_config)
      client = create(debug_token: token, log_level: ConvertSdk::LogLevel::TRACE)

      expect(requests_made).to eq(3)
      expect(client.config_available?).to be(true)
      expect(lines_at(:warn).size).to eq(2)
      expect(sink.joined).not_to include(token)
    end
  end

  describe "refresh tick" do
    it "makes exactly 3 attempts when all time out, keeps the snapshot and warns once" do
      stub_request(:get, config_url)
        .to_return(ok_config).then
        .to_timeout
      client = create
      expect(requests_made).to eq(1)
      sleeps.clear

      client.send(:refresh_config)

      expect(requests_made).to eq(4)
      expect(client.data_manager.account_id).to eq("10022898")
      expect(sink.messages.grep(/refresh failed, serving cached config/).size).to eq(1)
      expect(sleeps).to eq([0.1, 0.3])
    end
  end

  describe "get_config_by_experience" do
    it "makes exactly 1 request on a 503 and does not retry" do
      stub_request(:get, config_url).to_return(ok_config)
      client = create
      stub_request(:get, config_url)
        .with(query: hash_including("exp" => "42"))
        .to_return(service_unavailable)

      result = client.api_manager.get_config_by_experience("42")

      expect(result).to be_nil
      experience_request = a_request(:get, config_url).with(query: hash_including("exp" => "42"))
      expect(experience_request).to have_been_made.once
      expect(requests_made).to eq(2)
      expect(sleeps).to be_empty
    end
  end
end
