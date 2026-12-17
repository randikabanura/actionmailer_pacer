# frozen_string_literal: true

require "test_helper"

class SmtpMailer < ActionMailer::Base
  default from: "from@example.com"
  pace_deliveries :smtp, limits: [{ count: 80, per: 1.second }], max_wait: 60
  def hello(to) = mail(to: to, subject: "Hi", body: "Hello")
end

class TwoLimitsMailer < ActionMailer::Base
  default from: "from@example.com"
  pace_deliveries :two, limits: [{ count: 80, per: 1.second }, { count: 100, per: 1.day }]
  def hello(to) = mail(to: to, subject: "Hi", body: "Hello")
end

class ThrottledMailer < ActionMailer::Base
  default from: "from@example.com"
  pace_deliveries :throttled, limits: [{ count: 40, per: 1.second }], max_wait: 0.5,
                              throttled_by: ->(error) { 1.second if error.message.include?("Maximum sending rate") }
  def hello(to) = mail(to: to, subject: "Hi", body: "Hello")
end

# Several processes with several threads each, sending through a fake provider
# that refuses anything above its limit.
class ProcessesTest < PacerTest
  PROCESSES = 4
  THREADS = 5
  EMAILS = 400

  def test_redis_keeps_400_emails_under_the_limit = send_from_many_processes(:redis)
  def test_database_keeps_400_emails_under_the_limit = send_from_many_processes(:database)

  def test_redis_sends_100_of_150_emails_and_reschedules_50 = use_up_a_daily_limit(:redis)
  def test_database_sends_100_of_150_emails_and_reschedules_50 = use_up_a_daily_limit(:database)

  def test_redis_recovers_when_the_provider_allows_less = send_through_a_slower_provider(:redis)
  def test_database_recovers_when_the_provider_allows_less = send_through_a_slower_provider(:database)

  private

  # The gem allows 40 per second and the provider only 20, as when another app
  # uses the same account. Each process runs its own jobs again until none is left.
  def send_through_a_slower_provider(store)
    TestStores.use(store)
    ActionMailerPacer.config.on_store_error = :raise
    server = FakeSmtpServer.new(limit: 20)
    ThrottledMailer.delivery_method = :smtp
    ThrottledMailer.smtp_settings = { address: "127.0.0.1", port: server.port, enable_starttls: false }
    pids = Array.new(3) { |process| fork { exit!(run_until_all_sent(process) ? 0 : 1) } }
    pids.each { |pid| assert_predicate Process.wait2(pid).last, :success? }

    refute_empty server.refused
    assert_operator server.refused.size, :<, 90
    assert_equal 90, server.accepted.size
    assert_equal 90, server.accepted.map(&:last).uniq.size
  ensure
    server&.stop
  end

  def run_until_all_sent(process)
    queue = ActiveJob::Base.queue_adapter.enqueued_jobs
    30.times { |i| ThrottledMailer.hello("p#{process}-#{i}@example.com").deliver_later }
    until queue.empty?
      queue.shift(queue.size).map do |job|
        Thread.new do
          sleep [job[:at] - Time.now.to_f, 0].max if job[:at]
          ActiveJob::Base.execute(job.select { |key, _| key.is_a?(String) })
        end
      end.each(&:join)
    end
    true
  rescue StandardError => e
    warn e.full_message
    false
  end

  def use_up_a_daily_limit(store)
    TestStores.use(store)
    ActionMailerPacer.config.on_store_error = :raise
    pids = []
    counts = Array.new(3) do
      reader, writer = IO.pipe
      pids << fork do
        Array.new(5) do |thread|
          Thread.new do
            10.times do |i|
              run_job(TwoLimitsMailer, :hello, "p#{thread}-#{i}@example.com")
            end
          end
        end.each(&:join)
        rescheduled = ActiveJob::Base.queue_adapter.enqueued_jobs.size
        writer.write("#{MemoryDelivery.deliveries.size} #{rescheduled}")
        writer.close
        exit!(0)
      end
      writer.close
      reader
    end.map { |reader| reader.read.split.map(&:to_i) }
    pids.each { |pid| Process.wait(pid) }

    assert_equal [100, 50], counts.transpose.map(&:sum)
  end

  def send_from_many_processes(store)
    TestStores.use(store)
    # An email that goes out because the store failed would hide a bug here.
    ActionMailerPacer.config.on_store_error = :raise
    server = FakeSmtpServer.new(limit: 100)
    SmtpMailer.delivery_method = :smtp
    SmtpMailer.smtp_settings = { address: "127.0.0.1", port: server.port, enable_starttls: false }

    time = elapsed do
      pids = Array.new(PROCESSES) { |process| fork { exit!(send_share(process) ? 0 : 1) } }
      pids.each { |pid| assert_predicate Process.wait2(pid).last, :success? }
    end

    assert_empty server.refused
    assert_equal EMAILS, server.accepted.map(&:last).uniq.size
    assert_operator time, :>=, (EMAILS - 1) / 80.0
  ensure
    server&.stop
  end

  def send_share(process)
    share = EMAILS / PROCESSES / THREADS
    Array.new(THREADS) do |thread|
      Thread.new { share.times { |i| run_job(SmtpMailer, :hello, "p#{process}-#{thread}-#{i}@example.com") } }
    end.each(&:join)
    true
  rescue StandardError => e
    warn e.full_message
    false
  end
end
