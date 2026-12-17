# frozen_string_literal: true

require "test_helper"
require "redis-clustering"

class ClusterMailer < ActionMailer::Base
  default from: "from@example.com", to: "one@example.com"
  pace_deliveries :cluster, limits: [{ count: 100, per: 1.second }, { count: 3, per: 1.day }]
  def hello = mail(subject: "Hi", body: "Hello")
end

# A script fails on a cluster when its keys are on different servers.
class RedisClusterTest < PacerTest
  LIMITS = [{ count: 10, per: 1 }, { count: 3, per: 1.day }].map { |limit| ActionMailerPacer::Limit.parse(limit) }
  NAMES = %w[a b c d e f g h].freeze # Enough to use all servers.

  class << self
    def cluster = @cluster ||= Servers::RedisCluster.new.tap { |cluster| Minitest.after_run { cluster.stop } }
  end

  CLIENTS = {
    "redis" => -> { Redis::Cluster.new(nodes: cluster.urls) },
    "a_pool_of_redis" => -> { ConnectionPool.new(size: 3) { Redis::Cluster.new(nodes: cluster.urls) } },
    "redis_client" => -> { RedisClient.cluster(nodes: cluster.urls, protocol: 2).new_client },
    "a_pool_of_redis_client" => -> { RedisClient.cluster(nodes: cluster.urls, protocol: 2).new_pool(size: 3) }
  }.freeze

  CLIENTS.each do |name, client|
    define_method(:"test_works_with_#{name}") do
      skip "the cluster needs Redis 7" unless Servers::RedisCluster.supported?

      TestStores.use(:redis, client: self.class.instance_exec(&client))
      store = ActionMailerPacer.config.store
      NAMES.each do |limit|
        limit = "#{limit}_#{name}"
        bookings = Array.new(4) { store.book(limit, LIMITS, cost: 1, max_wait: 5, line: :normal) }
        assert_equal [true, true, true, false], bookings.map(&:booked?)
        assert_operator bookings.last.place, :>, 80_000
        assert_equal 3, store.used(limit, LIMITS).last
        store.pause(limit, 100_000)
        assert_operator store.book(limit, LIMITS, cost: 1, max_wait: 5).wait, :>, 99_000
      end
    end
  end

  def test_mail_is_paced
    skip "the cluster needs Redis 7" unless Servers::RedisCluster.supported?

    TestStores.use(:redis, client: self.class.instance_exec(&CLIENTS["redis"]))
    ActionMailerPacer.config.on_store_error = :raise
    5.times { run_job(ClusterMailer, :hello) }
    assert_equal 3, MemoryDelivery.deliveries.size
    assert_equal 2, ActiveJob::Base.queue_adapter.enqueued_jobs.size
    assert_equal 3, ActionMailerPacer.usage(:cluster).last.used
  end
end
