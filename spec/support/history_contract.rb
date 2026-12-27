RSpec.shared_examples "a rollout history backend" do
  let(:rollout) { Rollout.new(adapter: backend, logging: logging) }
  let(:logging) { true }
  let(:feature) { :foo }

  describe "#stale" do
    let(:logging) { { global: true } }

    it "uses the latest visible change and leaves feature state and history alone" do
      allow(Time).to receive(:now).and_return(Time.utc(2026, 1, 1))
      rollout.activate(:on)
      rollout.activate(:off)
      rollout.deactivate(:off)
      rollout.activate(:hidden)
      rollout.logging.delete(:hidden)
      rollout.logging.without { rollout.activate(:unknown) }
      rollout.activate(:edited)
      allow(Time).to receive(:now).and_return(Time.utc(2026, 1, 2))
      rollout.set_feature_data(:edited, description: "Updated")
      cutoff = rollout.logging.updated_at(:edited)
      events = rollout.logging.global_events
      states = rollout.feature_states

      expect(rollout.stale(before: cutoff).map(&:name)).to eq [:on, :off]
      expect(rollout.stale(before: cutoff + 1).map(&:name)).to eq [:on, :off, :edited]
      expect(rollout.feature_states).to eq states
      expect(rollout.logging.global_events).to eq events
    end

    it "keeps batch timestamps aligned with repeated and missing names" do
      rollout.activate(:on)
      rollout.activate(:other)
      names = [:other, :missing, :on, :other]
      expect(backend.feature_update_times(names)).to eq names.map { |name| rollout.logging.updated_at(name) }
      expect(backend.feature_update_times([])).to eq []
    end
  end

  it "persists feature events oldest-to-newest" do
    rollout.activate_percentage(feature, 50)
    rollout.activate_percentage(feature, 75)
    rollout.activate_group(feature, :hipsters)

    events = rollout.logging.events(feature)
    expect(events.map(&:name)).to eq %w[update update update]
    expect(events.map { |event| event.data }).to eq [
      { before: { percentage: 0 }, after: { percentage: 50 } },
      { before: { percentage: 50 }, after: { percentage: 75 } },
      { before: { groups: [] }, after: { groups: ["hipsters"] } },
    ]
    expect(rollout.logging.updated_at(feature)).to_not be_nil
  end

  it "does not write a history event when a double-precision percentage is unchanged" do
    percentage = 33.333333333333336
    rollout.activate_percentage(feature, percentage)

    expect do
      rollout.activate_percentage(feature, percentage)
    end.not_to change { rollout.logging.events(feature).count }

    expect(rollout.get(feature).percentage).to eq percentage
  end

  it "persists metadata changes and actor context" do
    rollout.logging.with_context(actor: "alice") do
      rollout.with_feature(feature) do |current|
        current.percentage = 25.0
        current.data.update(description: "New navigation")
      end
    end

    event = rollout.logging.last_event(feature)
    expect(event.data).to eq(
      before: { percentage: 0, "data.description": nil },
      after: { percentage: 25.0, "data.description": "New navigation" },
    )
    expect(event.context).to eq(actor: "alice")
    expect(rollout.logging.events(feature).count).to eq 1
  end

  context "history truncation" do
    let(:logging) { { history_length: 1 } }

    it "keeps only the configured number of events" do
      rollout.activate_percentage(feature, 25)
      rollout.activate_percentage(feature, 30)

      expect(rollout.logging.events(feature).map { |event| event.data[:after][:percentage] }).to eq [30]
    end
  end

  context "global logs" do
    let(:logging) { { global: true } }

    it "logs changes across features oldest-to-newest" do
      rollout.activate_percentage("foo", 25)
      rollout.activate_percentage("bar", 30)
      rollout.activate_percentage("baz", 40)

      expect(rollout.logging.global_events.map(&:feature)).to eq %w[foo bar baz]
      expect(rollout.logging.global_events(limit: 2).map(&:feature)).to eq %w[bar baz]
    end
  end

  it "removes feature history on delete" do
    rollout.activate_percentage(feature, 25)
    rollout.delete(feature)

    expect(rollout.logging.events(feature)).to eq []
  end

  it "records a global-only delete event for an existing feature" do
    logged_rollout = Rollout.new(adapter: backend, logging: { global: true, history_length: 2 })
    logged_rollout.activate_percentage(feature, 25)
    logged_rollout.logging.with_context(actor: "alice") { logged_rollout.delete(feature) }

    event = logged_rollout.logging.global_events.last
    expect(event.name).to eq "delete"
    expect(event.feature).to eq feature.to_s
    expect(event.data).to eq({})
    expect(event.context).to eq(actor: "alice")
    expect(logged_rollout.logging.events(feature)).to eq []
    expect(logged_rollout.logging.updated_at(feature)).to be_nil
    expect(backend.feature_names.map(&:to_s)).not_to include(feature.to_s)
  end

  it "does not record deletions of missing features and honors global history length" do
    logged_rollout = Rollout.new(adapter: backend, logging: { global: true, history_length: 1 })
    logged_rollout.activate_percentage(feature, 25)
    logged_rollout.delete(feature)
    expect(logged_rollout.logging.global_events.map(&:name)).to eq ["delete"]

    logged_rollout.delete(feature)

    expect(logged_rollout.logging.global_events.map(&:name)).to eq ["delete"]
  end

  it "does not add a delete event when global history is disabled" do
    logged_rollout = Rollout.new(adapter: backend, logging: { global: false })
    logged_rollout.activate_percentage(feature, 25)

    logged_rollout.delete(feature)

    expect(logged_rollout.logging.global_events).to eq []
    expect(logged_rollout.logging.events(feature)).to eq []
  end

  it "does not retain a delete event when history length is zero" do
    logged_rollout = Rollout.new(adapter: backend, logging: { global: true, history_length: 0 })
    logged_rollout.activate_percentage(feature, 25)

    logged_rollout.delete(feature)

    expect(logged_rollout.logging.global_events).to eq []
    expect(logged_rollout.logging.events(feature)).to eq []
  end

  it "keeps feature history on clear!" do
    rollout.activate_percentage(feature, 25)
    rollout.clear!

    expect(rollout.features).to eq []
    expect(rollout.logging.events(feature).map { |event| event.data[:after][:percentage] }).to eq [25, 0]
  end

  it "keeps feature history when deleting without logging" do
    rollout.activate_percentage(feature, 25)

    Rollout.new(adapter: backend).delete(feature)

    expect(rollout.exists?(feature)).to be_falsey
    expect(rollout.logging.events(feature)).not_to eq []
  end

  it "logging.delete removes feature history only" do
    rollout.activate_percentage(feature, 25)
    rollout.logging.delete(feature)

    expect(rollout.logging.events(feature)).to eq []
    expect(rollout.logging.updated_at(feature)).to be_nil
    expect(rollout.get(feature).percentage).to eq 25
  end

  it "adapter delete_feature preserves history" do
    rollout.activate_percentage(feature, 25)
    rollout.adapter.delete_feature(feature)

    expect(rollout.exists?(feature)).to be_falsey
    expect(rollout.logging.events(feature)).not_to eq []
  end

  it "returns the newest events oldest-to-newest when limited" do
    rollout.activate_percentage(feature, 25)
    rollout.activate_percentage(feature, 50)
    rollout.activate_percentage(feature, 75)

    expect(rollout.logging.events(feature, limit: 2).map { |event| event.data[:after][:percentage] }).to eq [50, 75]
    expect(rollout.logging.events(feature, limit: 0)).to eq []
    expect(rollout.logging.last_event(feature).data[:after][:percentage]).to eq 75
  end

  it "rejects an invalid history limit" do
    expect { rollout.logging.events(feature, limit: -1) }.to raise_error(ArgumentError)
    expect { rollout.adapter.feature_events(feature, limit: 1.5) }.to raise_error(ArgumentError)
  end
end
