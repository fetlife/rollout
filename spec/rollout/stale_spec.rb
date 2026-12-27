require "spec_helper"

RSpec.describe Rollout, "#stale" do
  let(:adapter) { RolloutMemoryBackend.new }
  let(:rollout) { Rollout.new(adapter: adapter, logging: true, use_sets: true) }
  let(:cutoff) { Time.utc(2026, 1, 1) }

  it "explains when history is unavailable" do
    expect { Rollout.new(adapter: adapter).stale(before: cutoff) }
      .to raise_error(ArgumentError, /logging/)
    expect { Rollout.new(adapter: Object.new, logging: true).stale(before: cutoff) }
      .to raise_error(ArgumentError, /feature_updated_at/)
  end

  it "requires a Time even when there are no features" do
    expect { rollout.stale(before: "yesterday") }.to raise_error(ArgumentError, /Time/)
  end

  it "only checks history for settled features, including on older adapters" do
    rollout.activate(:enabled)
    rollout.activate(:disabled)
    rollout.deactivate(:disabled)
    rollout.activate_percentage(:gradual, 99.9)
    rollout.activate_user(:targeted, 7)
    rollout.activate(:staff)
    rollout.activate_group(:staff, :employees)
    rollout.activate(:boundary)
    rollout.activate(:newer)
    rollout.activate(:unknown)

    expect(adapter).to receive(:fetch_features).once.and_call_original
    expect(adapter).to receive(:feature_updated_at).with(:enabled).and_return(cutoff - 60)
    expect(adapter).to receive(:feature_updated_at).with(:disabled).and_return(cutoff - 1)
    expect(adapter).to receive(:feature_updated_at).with(:boundary).and_return(cutoff)
    expect(adapter).to receive(:feature_updated_at).with(:newer).and_return(cutoff + 1)
    expect(adapter).to receive(:feature_updated_at).with(:unknown).and_return(nil)

    result = rollout.stale(before: cutoff)
    expect(result).to all(be_a(Rollout::Feature))
    expect(result.map(&:name)).to eq [:enabled, :disabled]
    expect(result.map(&:percentage)).to eq [100, 0]
  end

  it "does not fetch timestamps without candidates" do
    expect(adapter).not_to receive(:feature_updated_at)
    expect(rollout.stale(before: cutoff)).to eq []
    rollout.activate_group(:partial, :staff)
    expect(rollout.stale(before: cutoff)).to eq []
  end
end
