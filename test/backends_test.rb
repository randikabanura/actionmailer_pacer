# frozen_string_literal: true

require "test_helper"
require "rbconfig"

# Starts real workers in their own processes.
class BackendsTest < PacerTest
  APP = File.expand_path("support/app.rb", __dir__)

  WORKERS = {
    "sidekiq" => ["sidekiq", "-r", APP, "-c", "5", "-q", "default"],
    "solid_queue" => [RbConfig.ruby, "-Ilib", APP, "solid_queue"]
  }.freeze

  def test_sidekiq_with_redis
    # 20 through Active Job and 10 from one native Sidekiq job.
    assert_paced run_backend("sidekiq", emails: 30)
  end

  def test_solid_queue_with_a_database
    assert_paced run_backend("solid_queue", emails: 20)
  end

  def test_sidekiq_reschedules = assert_rescheduled(run_backend("sidekiq", emails: 20, reschedule: true))
  def test_solid_queue_reschedules = assert_rescheduled(run_backend("solid_queue", emails: 20, reschedule: true))

  private

  def assert_paced(times)
    assert_operator times.last - times.first, :>=, (times.size - 1) / 20.0 - 0.1
  end

  # The limit is 10 in 3 seconds, and jobs wait at most half a second.
  def assert_rescheduled(times)
    assert_operator times[10] - times[0], :>=, 2.9
    assert_operator times[9] - times[0], :<, 2
  end

  # Returns when each email arrived.
  def run_backend(backend, emails:, reschedule: false)
    # Solid Queue's own queries fail with "database is locked" there.
    skip "Solid Queue with SQLite needs Rails 8" if backend == "solid_queue" && ActiveRecord.version < Gem::Version.new("8")
    skip "Sidekiq needs Redis 7" if backend == "sidekiq" && TestStores.redis_version < Gem::Version.new("7")

    Dir.mktmpdir do |root|
      write_app_files(root)
      server = FakeSmtpServer.new(limit: 25)
      log = File.join(root, "worker.log")
      env = { "BACKEND" => backend, "APP_ROOT" => root, "SMTP_PORT" => server.port.to_s,
              "REDIS_URL" => TestStores.redis_url, "RESCHEDULE" => ("1" if reschedule), "RUBYLIB" => File.expand_path("../lib", __dir__) }

      assert system(env, RbConfig.ruby, APP, "enqueue"), "could not enqueue"
      pid = spawn(env, *WORKERS.fetch(backend), out: log, err: log)
      wait_for(emails, server)

      assert_equal emails, server.accepted.map(&:last).uniq.size, File.read(log)
      assert_equal emails, server.accepted.size
      assert_empty server.refused
      refute_match(/LimitReached|Sent without pacing/, File.read(log))
      server.accepted.map(&:first).sort
    ensure
      if pid
        Process.kill(:TERM, pid)
        Process.wait(pid)
      end
      server&.stop
    end
  end

  def wait_for(emails, server)
    600.times do
      return if server.accepted.size >= emails

      sleep 0.1
    end
  end

  def write_app_files(root)
    FileUtils.mkdir_p("#{root}/config")
    database = ->(name) { { "adapter" => "sqlite3", "database" => "#{root}/#{name}.sqlite3", "pool" => 20, "timeout" => 5000 } }
    File.write("#{root}/config/database.yml",
               { "test" => { "primary" => database.("app"),
                             "queue" => database.("queue").merge("migrations_paths" => "db/queue_migrate") } }.to_yaml)
    File.write("#{root}/config/queue.yml",
               { "test" => { "dispatchers" => [{ "polling_interval" => 1 }],
                             "workers" => [{ "queues" => "*", "threads" => 5, "polling_interval" => 0.1 }] } }.to_yaml)
    ActionMailerPacer::Generators::InstallGenerator.start(["--quiet"], destination_root: root)
  end
end
