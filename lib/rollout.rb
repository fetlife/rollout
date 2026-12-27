# frozen_string_literal: true

require 'rollout/definition'
require 'rollout/feature'
require 'rollout/logging'
require 'rollout/version'
require 'zlib'
require 'set'
require 'json'
require 'observer'

class Rollout
  include Observable

  RAND_BASE = (2**32 - 1) / 100.0

  class << self
    attr_writer :definitions_path

    def definitions_path
      return @definitions_path if defined?(@definitions_path)

      File.expand_path(File.join('config', 'rollouts'))
    end

    # Reads the folder on every call, so new files show up without a restart.
    def definitions
      folder = definitions_path&.to_s
      return {} unless folder && File.directory?(folder)

      # Dir.entries rather than a glob, so brackets or asterisks in the folder's path are taken literally.
      Dir.entries(folder).grep(/\A[^.].*\.yml\z/).sort.each_with_object({}) do |file, definitions|
        definition = Definition.load(File.join(folder, file))
        definitions[definition.name] = definition
      end
    end
  end

  attr_reader :options, :adapter

  def initialize(adapter:, **options)
    @adapter = adapter
    @options = options
    @groups  = { all: ->(_user) { true } }

    extend(Logging) if options[:logging]
  end

  def groups
    @groups.keys
  end

  def activate(feature)
    with_feature(feature) do |f|
      f.percentage = 100
    end
  end

  def deactivate(feature)
    with_feature(feature, &:clear)
  end

  def delete(feature)
    return @adapter.delete_feature(feature) unless respond_to?(:logging)

    if @adapter.respond_to?(:delete_feature_with_history)
      @adapter.delete_feature_with_history(
        feature,
        event: logging.delete_event_for(feature),
        history_length: logging.history_length,
      )
    else
      @adapter.delete_feature(feature)
      logging.delete(feature)
    end
  end

  def set(feature, desired_state)
    with_feature(feature) do |f|
      if desired_state
        f.percentage = 100
      else
        f.clear
      end
    end
  end

  def activate_group(feature, group)
    with_feature(feature) do |f|
      f.add_group(group)
    end
  end

  def deactivate_group(feature, group)
    with_feature(feature) do |f|
      f.remove_group(group)
    end
  end

  def activate_user(feature, user)
    with_feature(feature) do |f|
      f.add_user(user)
    end
  end

  def deactivate_user(feature, user)
    with_feature(feature) do |f|
      f.remove_user(user)
    end
  end

  def activate_users(feature, users)
    with_feature(feature) do |f|
      users.each { |user| f.add_user(user) }
    end
  end

  def deactivate_users(feature, users)
    with_feature(feature) do |f|
      users.each { |user| f.remove_user(user) }
    end
  end

  def set_users(feature, users)
    with_feature(feature) do |f|
      f.users = []
      users.each { |user| f.add_user(user) }
    end
  end

  def define_group(group, &block)
    @groups[group.to_sym] = block
  end

  def active?(feature, user = nil)
    feature = get(feature)
    feature.active?(user)
  end

  def user_in_active_users?(feature, user = nil)
    feature = get(feature)
    feature.user_in_active_users?(user)
  end

  def inactive?(feature, user = nil)
    !active?(feature, user)
  end

  def activate_percentage(feature, percentage)
    with_feature(feature) do |f|
      f.percentage = percentage
    end
  end

  def deactivate_percentage(feature)
    with_feature(feature) do |f|
      f.percentage = 0
    end
  end

  def active_in_group?(group, user)
    f = @groups[group.to_sym]
    f&.call(user)
  end

  def get(feature)
    Feature.new(
      state: @adapter.fetch_feature(feature),
      rollout: self,
      options: @options,
      name: feature,
    )
  end

  def set_feature_data(feature, data)
    with_feature(feature) do |f|
      f.data.merge!(data) if data.is_a? Hash
    end
  end

  def clear_feature_data(feature)
    with_feature(feature) do |f|
      f.data = {}
    end
  end

  def multi_get(*features)
    return [] if features.empty?

    @adapter.fetch_features(features).zip(features).map do |state, name|
      Feature.new(state: state, rollout: self, options: @options, name: name)
    end
  end

  def features
    @adapter.feature_names.map(&:to_sym)
  end

  def stale(before:)
    validate_stale_query!(before)
    settled = multi_get(*features).select { |feature| settled?(feature) }
    return [] if settled.empty?

    times = logging.update_times(settled.map(&:name))
    settled.zip(times).select { |_, time| time && time < before }.map(&:first)
  end

  def feature_states(user = nil)
    multi_get(*features).each_with_object({}) do |f, hash|
      hash[f.name] = f.active?(user)
    end
  end

  def active_features(user = nil)
    multi_get(*features).select do |f|
      f.active?(user)
    end.map(&:name)
  end

  def clear!
    features.each do |feature|
      with_feature(feature, &:clear)
      @adapter.delete_feature(feature)
    end
    @adapter.clear_features
  end

  def exists?(feature)
    @adapter.feature_exists?(feature)
  end

  def with_feature(feature)
    mutated = nil
    before = nil
    capture_logging = logging_capture?
    notify = count_observers > 0
    snapshot = notify || capture_logging

    @adapter.mutate_feature(feature) do |current_state|
      mutated = Feature.new(
        state: current_state,
        rollout: self,
        options: @options,
        name: feature,
      )
      before = mutated.deep_clone if snapshot
      yield mutated

      state = mutated.to_feature_state
      mutated = Feature.new(
        state: state,
        rollout: self,
        options: @options,
        name: feature,
      )
      event = capture_logging ? logging.event_for(before, mutated) : nil
      result = { state: state, event: event }
      if event
        result[:history_length] = logging.history_length
        result[:global] = logging.global
      end
      result
    end

    if notify
      changed
      notify_observers(:update, before, mutated)
    end

    mutated
  end

  private

  def validate_stale_query!(before)
    raise ArgumentError, 'before must be a Time' unless before.is_a?(Time)
    raise ArgumentError, 'stale requires logging to be enabled' unless respond_to?(:logging)
    return if @adapter.respond_to?(:feature_updated_at)

    raise ArgumentError, 'stale requires an adapter that implements feature_updated_at'
  end

  def settled?(feature)
    (feature.percentage.zero? || feature.percentage == 100) && feature.users.empty? && feature.groups.empty?
  end

  def logging_capture?
    respond_to?(:logging) && logging.logging_enabled?
  end
end
