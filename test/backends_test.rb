# frozen_string_literal: true

require "test_helper"
require "rbconfig"

# Runs the real workers of each job backend in their own processes. Every
# backend must wait for its turn, and bring back jobs that were rescheduled.
class BackendsTest < PacerTest
  APP = File.expand_path("support/app.rb", __dir__)
  RUN_APP = [RbConfig.ruby, APP].freeze

  Backend = Data.define(:workers, :store, :native) do
    def initialize(workers:, store:, native: false) = super
  end

  BACKENDS = {
    "async" => Backend.new(store: "redis", workers: [[*RUN_APP, "async"]]),
    "delayed_job" => Backend.new(store: "database", workers: [[*RUN_APP, "delayed_job"]]),
    "good_job" => Backend.new(store: "database", workers: [%w[good_job start --max-threads=5 --poll-interval=1]]),
    "resque" => Backend.new(store: "redis", native: true,
                            workers: [[*RUN_APP, "resque"], [*RUN_APP, "resque_scheduler"]]),
    "sidekiq" => Backend.new(store: "redis", native: true, workers: [["sidekiq", "-r", APP, "-c", "5", "-q", "default"]]),
    "solid_queue" => Backend.new(store: "queue_database", workers: [[*RUN_APP, "solid_queue"]])
  }.freeze

  BACKENDS.each do |name, backend|
    # 20 emails through Active Job, and 10 from one native job.
    define_method(:"test_#{name}_waits") do
      accepted = run_backend(name, emails: backend.native ? 30 : 20)
      assert_spread_out accepted
      # On its own too: without waiting, the native job would send all at once.
      assert_spread_out accepted.select { |_, to| to.include?("native") } if backend.native
    end

    # The limit is 10 in 3 seconds, and jobs wait at most half a second.
    define_method(:"test_#{name}_reschedules") do
      times = run_backend(name, emails: 20, reschedule: true).map(&:first)
      assert_operator times[10] - times[0], :>=, 2.6 # The first can arrive late.
      assert_operator times[9] - times[0], :<, 2.5
    end
  end

  private

  # The limit is 20 per second, so the emails are 50 ms apart on average. On a
  # slow machine the first can arrive late, so accept a bit less.
  def assert_spread_out(accepted)
    times = accepted.map(&:first)
    assert_operator times.last - times.first, :>=, (times.size - 1) / 20.0 * 0.7
  end

  def skip_unless_supported(name)
    case name
    when "solid_queue"
      # Solid Queue's own queries fail with "database is locked" there.
      skip "Solid Queue with SQLite needs Rails 8" if ActiveRecord.version < Gem::Version.new("8")
    when "sidekiq"
      skip "Sidekiq needs Redis 7" if TestStores.redis_version < Gem::Version.new("7")
    when "good_job"
      skip "GoodJob needs PostgreSQL" unless postgresql?
    end
  end

  def postgresql? = TestStores.database_url.start_with?("postgres")

  # Returns the time and address of each email, in the order they arrived.
  def run_backend(name, emails:, reschedule: false)
    skip_unless_supported(name)

    Dir.mktmpdir do |root|
      pids = []
      server = FakeSmtpServer.new(limit: 25)
      write_app_files(root, name)
      env = { "BACKEND" => name, "STORE" => BACKENDS.fetch(name).store, "APP_ROOT" => root,
              "SMTP_PORT" => server.port.to_s, "REDIS_URL" => TestStores.redis_url,
              "RESCHEDULE" => ("1" if reschedule), "RUBYLIB" => File.expand_path("../lib", __dir__) }
      log = File.join(root, "worker.log")

      assert system(env, *RUN_APP, "enqueue"), "could not enqueue" unless name == "async"
      pids = BACKENDS.fetch(name).workers.map { |command| spawn(env, *command, chdir: root, %i[out err] => [log, "a"]) }
      wait_for(emails, server)

      assert_equal emails, server.accepted.map(&:last).uniq.size, File.read(log)
      assert_equal emails, server.accepted.size
      assert_empty server.refused
      refute_match(/LimitReached|Sent without pacing/, File.read(log))
      server.accepted.sort_by(&:first)
    ensure
      pids.each { |pid| Process.kill(:TERM, pid) }
      pids.each { |pid| Process.wait(pid) }
      server&.stop
      delete_resque_keys if name == "resque"
    end
  end

  def wait_for(emails, server)
    600.times do
      return if server.accepted.size >= emails

      sleep 0.1
    end
  end

  def write_app_files(root, name)
    FileUtils.mkdir_p("#{root}/config")
    File.write("#{root}/config/environment.rb", "require #{APP.inspect}\n") # For the good_job command.
    File.write("#{root}/config/database.yml", { "test" => databases(root, name) }.to_yaml)
    File.write("#{root}/config/queue.yml",
               { "test" => { "dispatchers" => [{ "polling_interval" => 1 }],
                             "workers" => [{ "queues" => "*", "threads" => 5, "polling_interval" => 0.1 }] } }.to_yaml)
    ActionMailerPacer::Generators::InstallGenerator.start(["--quiet"], destination_root: root)
  end

  def databases(root, name)
    return { "primary" => postgresql_schema } if name == "good_job"

    sqlite = ->(file) { { "adapter" => "sqlite3", "database" => "#{root}/#{file}.sqlite3", "pool" => 20, "timeout" => 5000 } }
    { "primary" => sqlite.("app"), "queue" => sqlite.("queue").merge("migrations_paths" => "db/queue_migrate") }
  end

  # A schema of its own, so the app's tables do not mix with those of other tests.
  def postgresql_schema
    TestStores.prepare_database
    ActiveRecord::Base.connection.execute("DROP SCHEMA IF EXISTS pacer_test_app CASCADE; CREATE SCHEMA pacer_test_app")
    { "url" => TestStores.database_url, "pool" => 20, "schema_search_path" => "pacer_test_app" }
  end

  def delete_resque_keys
    redis = TestStores.redis_client
    keys = redis.call("KEYS", "pacer_test_resque:*")
    redis.call("DEL", *keys) if keys.any?
  end
end
