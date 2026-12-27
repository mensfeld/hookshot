# frozen_string_literal: true

require "rails_helper"

RSpec.describe Hookshot::Settings do
  {
    "RETENTION_DAYS" => [ :retention_days, 30 ],
    "MAX_PAYLOAD_SIZE" => [ :max_payload_size, 1_048_576 ],
    "JOB_CONCURRENCY" => [ :job_concurrency, 1 ],
    "TARGET_CONCURRENCY" => [ :target_concurrency, 5 ]
  }.each do |name, (reader, default)|
    describe ".#{reader}" do
      around do |example|
        original = ENV.fetch(name, nil)
        example.run
      ensure
        ENV[name] = original
      end

      it "returns #{default} when #{name} is unset" do
        ENV.delete(name)

        expect(described_class.public_send(reader)).to eq(default)
      end

      it "returns the value when #{name} is a positive integer" do
        ENV[name] = "7"

        expect(described_class.public_send(reader)).to eq(7)
      end

      it "accepts underscores in #{name}" do
        ENV[name] = "1_000"

        expect(described_class.public_send(reader)).to eq(1000)
      end

      [ "", "0", "-5", "+7", " 7 ", "7\n", "1__0", "_1", "abc", "10MB", "1.5", "0x10" ].each do |value|
        it "rejects #{name}=#{value.inspect}" do
          ENV[name] = value

          expect { described_class.public_send(reader) }
            .to raise_error(described_class::InvalidError, "#{name} must be a positive integer, got #{value.inspect}")
          expect { described_class.validate! }.to raise_error(described_class::InvalidError, /\A#{name} /)
        end
      end
    end
  end

  describe ".target_concurrency with several worker processes" do
    around do |example|
      originals = %w[JOB_CONCURRENCY TARGET_CONCURRENCY].index_with { |name| ENV.fetch(name, nil) }
      example.run
    ensure
      originals.each { |name, value| ENV[name] = value }
    end

    { "1" => 5, "2" => 10, "3" => 10 }.each do |processes, limit|
      it "defaults to #{limit} with JOB_CONCURRENCY=#{processes}" do
        ENV["JOB_CONCURRENCY"] = processes
        ENV.delete("TARGET_CONCURRENCY")

        expect(described_class.target_concurrency).to eq(limit)
      end
    end

    it "keeps an explicit TARGET_CONCURRENCY" do
      ENV["JOB_CONCURRENCY"] = "3"
      ENV["TARGET_CONCURRENCY"] = "12"

      expect(described_class.target_concurrency).to eq(12)
    end
  end

  describe ".validate!" do
    it "passes when every setting is unset or valid" do
      expect { described_class.validate! }.not_to raise_error
    end
  end

  describe "config/initializers/settings.rb" do
    let(:initializer) { Rails.root.join("config/initializers/settings.rb") }

    around do |example|
      originals = described_class::DEFAULTS.keys.index_with { |name| ENV.fetch(name, nil) }
      example.run
    ensure
      originals.each { |name, value| ENV[name] = value }
    end

    it "boots with valid settings" do
      ENV["RETENTION_DAYS"] = "7"
      ENV["MAX_PAYLOAD_SIZE"] = "1_000_000"
      ENV["JOB_CONCURRENCY"] = "2"
      ENV["TARGET_CONCURRENCY"] = "2"

      expect { load initializer }.not_to raise_error
    end

    described_class::DEFAULTS.each_key do |name|
      it "refuses to boot with an invalid #{name}" do
        ENV[name] = "0"

        expect { load initializer }
          .to raise_error(described_class::InvalidError, "#{name} must be a positive integer, got \"0\"")
      end
    end
  end

  describe "config/queue.yml" do
    around do |example|
      originals = %w[JOB_CONCURRENCY RAILS_MAX_THREADS].index_with { |name| ENV.fetch(name, nil) }
      example.run
    ensure
      originals.each { |name, value| ENV[name] = value }
    end

    let(:workers) do
      YAML.safe_load(ERB.new(Rails.root.join("config/queue.yml").read).result, aliases: true).dig("production", "workers")
    end
    let(:default_workers) { workers.find { |worker| worker["queues"] == "default" } }

    def queues_of(worker)
      Array(worker["queues"]).map(&:to_s)
    end

    it "routes webhooks on worker threads that never deliver" do
      routing = workers.select { |worker| queues_of(worker).include?(RouteWebhookJob.new.queue_name) }
      delivering = workers.select { |worker| queues_of(worker).include?(DispatchJob.new.queue_name) }

      expect(routing).to be_present
      expect(delivering).to be_present
      expect(routing & delivering).to be_empty
    end

    it "captures errors on worker threads that never deliver" do
      capturing = workers.select { |worker| queues_of(worker).include?(Admin::ErrorCaptureJob.new.queue_name) }
      delivering = workers.select { |worker| queues_of(worker).include?(DispatchJob.new.queue_name) }

      expect(capturing).to be_present
      expect(capturing & delivering).to be_empty
    end

    it "claims routing jobs before error captures on the same worker" do
      queues = queues_of(workers.find { |worker| queues_of(worker).include?(RouteWebhookJob.new.queue_name) })
      capture = Admin::ErrorCaptureJob.new.queue_name

      expect(queues).to include(capture)
      expect(queues.index(RouteWebhookJob.new.queue_name)).to be < queues.index(capture)
    end

    [ "1", "2", "3" ].each do |processes|
      it "leaves delivery threads free when one target takes all its default slots with JOB_CONCURRENCY=#{processes}" do
        ENV["JOB_CONCURRENCY"] = processes

        expect(described_class.target_concurrency).to be < default_workers["threads"] * default_workers["processes"]
      end
    end

    { nil => 8, "3" => 8, "12" => 12 }.each do |web_threads, connections|
      it "has a database connection for each worker thread with RAILS_MAX_THREADS=#{web_threads.inspect}" do
        ENV["RAILS_MAX_THREADS"] = web_threads
        databases = YAML.safe_load(ERB.new(Rails.root.join("config/database.yml").read).result, aliases: true)["production"]
        threads = workers.pluck("threads").max

        expect(databases.dig("primary", "max_connections")).to eq(connections).and be >= threads
        # Solid Queue also needs a connection for polling and one for its heartbeat
        expect(databases.dig("queue", "max_connections")).to be >= threads + 2
      end
    end

    it "runs JOB_CONCURRENCY processes for the default queue" do
      ENV["JOB_CONCURRENCY"] = "3"

      expect(default_workers["processes"]).to eq(3)
    end

    it "raises the settings error for an invalid JOB_CONCURRENCY" do
      ENV["JOB_CONCURRENCY"] = "abc"

      expect { default_workers }.to raise_error(described_class::InvalidError, /JOB_CONCURRENCY/)
    end
  end
end
